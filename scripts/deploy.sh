#!/usr/bin/env bash
# Deploys Posit Package Manager, Connect, and Workbench into the Autopilot cluster created by
# ./scripts/infra.sh up, using Posit's Helm charts and the values files in values/.
#
# Usage:
#   ./scripts/deploy.sh all        # bootstrap + storage + gateway + install + pm-policy
#   ./scripts/deploy.sh bootstrap  # namespace, license / database / Workbench key Secrets
#   ./scripts/deploy.sh storage    # folder-setup job + static PersistentVolumes on Filestore
#   ./scripts/deploy.sh gateway    # shared internal Gateway (routes come from the charts)
#   ./scripts/deploy.sh install    # Package Manager -> Connect -> Workbench (helm upgrade --install)
#   ./scripts/deploy.sh pm-policy  # Package Manager vulnerability blocking rule (idempotent)
#   ./scripts/deploy.sh smoke      # call each product through the internal load balancer
#   ./scripts/deploy.sh forward    # port-forward all three to localhost (Ctrl-C to stop)
#   ./scripts/deploy.sh render     # write the rendered values + Kubernetes manifests to rendered/
#   ./scripts/deploy.sh status     # pods, volumes, routes, Gateway, labels
#   ./scripts/deploy.sh warnings   # Warning events (evictions, Autopilot rejections)
#   ./scripts/deploy.sh uninstall  # delete the namespace (Filestore data is kept)

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=../env.sh
source "${ROOT}/env.sh"

log()  { printf '\n==> %s\n' "$*"; }
die()  { printf '\n[error] %s\n' "$*" >&2; exit 1; }

STEP="${1:-}"
KCTX="${KCTX_AUTOPILOT}"
RENDER_DIR="${ROOT}/rendered"
mkdir -p "${RENDER_DIR}" "${SECRETS_DIR}" && chmod 700 "${SECRETS_DIR}"

# Package Manager vulnerability rule. The default "--min-severity=7.0" blocks versions with a high or
# critical vulnerability. "--vulns" blocks every version with ANY known vulnerability (strict); it also
# blocks content that asks for old versions, for example Connect gallery examples and extensions.
# Set it to "" for no blocking. Needs PM Enhanced or Advanced.
PM_VULN_RULE="${PM_VULN_RULE:---min-severity=7.0}"

# Always an explicit context, never whatever cluster happens to be current.
K()  { kubectl --context "${KCTX}" -n "${NAMESPACE}" "$@"; }
KC() { kubectl --context "${KCTX}" "$@"; }
H()  { helm --kube-context "${KCTX}" -n "${NAMESPACE}" "$@"; }

require_cluster() {
  KC config get-contexts -o name | grep -qx "${KCTX}" ||
    die "kube context ${KCTX} not found. Run ./scripts/infra.sh cluster"
}

lookup_infra() {
  # Cloud SQL through its Private Service Connect endpoint. The Gateway on a regional INTERNAL address.
  SQL_IP="$(gcloud compute addresses describe "${SQL_PSC_ADDRESS}" --region "${REGION}" --project "${PROJECT_ID}" --format='value(address)')"
  GW_IP="$(gcloud compute addresses describe "${GW_IP_NAME}" --region "${REGION}" --project "${PROJECT_ID}" --format='value(address)')"
  NFS_IP="$(gcloud filestore instances describe "${FILESTORE_INSTANCE}" --zone "${FILESTORE_LOCATION}" --project "${PROJECT_ID}" --format='value(networks[0].ipAddresses[0])')"
  [[ -n "${SQL_IP}" && -n "${GW_IP}" && -n "${NFS_IP}" ]] || die "Couldn't look up the SQL / Gateway / Filestore IPs. Run ./scripts/infra.sh status"
  DB_PASSWORD_FILE="${SECRETS_DIR}/db.password"
  [[ -s "${DB_PASSWORD_FILE}" ]] || die "Missing ${DB_PASSWORD_FILE}. Run ./scripts/infra.sh database"
  export SQL_IP GW_IP NFS_IP
}

apply_secret() {  # apply_secret <name> <kubectl create secret generic args...>
  local name="$1"; shift
  K create secret generic "${name}" "$@" --dry-run=client -o yaml | K apply -f -
}

ensure_file() {   # ensure_file <path> <command that prints contents>
  local f="$1"; shift
  [[ -s "$f" ]] || { "$@" > "$f"; chmod 600 "$f"; }
}

# ------------------------------------------------------------------------------------------------
step_bootstrap() {
  require_cluster; lookup_infra
  log "Namespace ${NAMESPACE}"
  KC create namespace "${NAMESPACE}" --dry-run=client -o yaml | KC apply -f -

  log "Secret posit-licenses"
  for f in "${LICENSE_WORKBENCH}" "${LICENSE_CONNECT}" "${LICENSE_PM}"; do
    [[ -s "$f" ]] || die "License file not found: $f (set LICENSE_* in env.sh)"
  done
  apply_secret posit-licenses \
    --from-file=workbench.lic="${LICENSE_WORKBENCH}" \
    --from-file=connect.lic="${LICENSE_CONNECT}" \
    --from-file=pm.lic="${LICENSE_PM}"

  log "Database Secrets (posit-db for Connect / Package Manager, workbench-database for Workbench)"
  apply_secret posit-db \
    --from-file=password-pm="${DB_PASSWORD_FILE}" \
    --from-file=password-connect="${DB_PASSWORD_FILE}"
  local dbconf="${RENDER_DIR}/database.conf"
  ( umask 077; cat > "${dbconf}" <<EOF
provider=postgresql
connection-uri=postgres://${DB_USER}@${SQL_IP}:5432/workbench?sslmode=require
password=$(cat "${DB_PASSWORD_FILE}")
EOF
  )
  apply_secret workbench-database --from-file=database.conf="${dbconf}"
  rm -f "${dbconf}"

  # Generated once and kept in .secrets/. If Workbench generated these itself, they'd change on
  # every `helm template` render (Argo CD, Flux), logging everyone out.
  log "Workbench keys (secure-cookie-key, launcher.pem)"
  ensure_file "${SECRETS_DIR}/secure-cookie-key" cat /proc/sys/kernel/random/uuid
  ensure_file "${SECRETS_DIR}/launcher.pem" openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048
  apply_secret workbench-secure-cookie-key --from-file=secure-cookie-key="${SECRETS_DIR}/secure-cookie-key"
  apply_secret workbench-launcher-pem --from-file=launcher.pem="${SECRETS_DIR}/launcher.pem"

  log "Workbench test user password (user: rstudio)"
  ensure_file "${SECRETS_DIR}/workbench-user.password" sh -c "openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 16"
  apply_secret workbench-test-user --from-file=password="${SECRETS_DIR}/workbench-user.password"
}

# ------------------------------------------------------------------------------------------------
step_storage() {
  require_cluster; lookup_infra
  log "Static PersistentVolumes on Filestore ${NFS_IP}:/${FILESTORE_SHARE}"
  envsubst '${NAMESPACE} ${NFS_IP} ${FILESTORE_SHARE}' < "${ROOT}/k8s/storage.yaml.tpl" > "${RENDER_DIR}/storage.yaml"
  K delete job posit-nfs-init --ignore-not-found
  KC apply -f "${RENDER_DIR}/storage.yaml"
  log "Waiting for the folder-setup job (the first pod on Autopilot can take a few minutes while a node starts)"
  K wait --for=condition=complete job/posit-nfs-init --timeout=600s || {
    K describe job posit-nfs-init | tail -20
    die "nfs-init job didn't complete. Check ./scripts/deploy.sh warnings"
  }
  K logs job/posit-nfs-init || echo "    (job completed; logs not available yet. Autopilot node agents can lag on a new node)"
}

# ------------------------------------------------------------------------------------------------
step_gateway() {
  require_cluster; lookup_infra
  log "Shared Gateway ${GW_NAMESPACE}/${GW_NAME} (${GATEWAY_CLASS}) on ${GW_IP}"
  envsubst '${NAMESPACE} ${GATEWAY_CLASS} ${GW_IP_NAME} ${GW_NAME} ${GW_NAMESPACE}' \
    < "${ROOT}/k8s/gateway.yaml.tpl" > "${RENDER_DIR}/gateway.yaml"
  KC apply -f "${RENDER_DIR}/gateway.yaml"
  echo "    HTTPRoutes and policies come from the charts (extraObjects in values/). New routes can take"
  echo "    up to ~10 minutes to work on every proxy (404 'fault filter abort' until then)."
}

# ------------------------------------------------------------------------------------------------
PRODUCTS="pm connect workbench"   # install order: Connect and Workbench point at Package Manager
chart_of()   { case "$1" in pm) echo rstudio/rstudio-pm;;  connect) echo rstudio/rstudio-connect;;  workbench) echo rstudio/rstudio-workbench;; esac; }
release_of() { case "$1" in pm) echo posit-pm;;            connect) echo posit-connect;;            workbench) echo posit-workbench;; esac; }
version_of() { case "$1" in pm) echo "${PM_CHART_VERSION}";; connect) echo "${CONNECT_CHART_VERSION}";; workbench) echo "${WORKBENCH_CHART_VERSION}";; esac; }
file_of()    { case "$1" in pm) echo package-manager;;     connect) echo connect;;                  workbench) echo workbench;; esac; }

# Duplicate keys in one YAML file are legal to most parsers and the LAST one silently wins,
# dropping whatever the earlier block set. Refuse to deploy a values file with one.
check_values() {
  python3 -I - "${ROOT}"/values/*.yaml <<'PY'
import sys, yaml
class Strict(yaml.SafeLoader): pass
def no_dupes(loader, node, deep=False):
    seen = set()
    for k, _ in node.value:
        key = loader.construct_object(k, deep=deep)
        if key in seen:
            raise yaml.YAMLError(f"duplicate key {key!r} at line {k.start_mark.line + 1}")
        seen.add(key)
    return loader.construct_mapping(node, deep)
Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, no_dupes)
bad = 0
for path in sys.argv[1:]:
    try:
        yaml.load(open(path), Loader=Strict)
    except yaml.YAMLError as e:
        print(f"[error] {path}: {e}"); bad = 1
sys.exit(bad)
PY
}

# values/<product>.yaml use ${VARIABLES} for the parts that depend on your environment. Fill them in.
render_values() {
  check_values || die "Fix the duplicate keys above (merge the blocks) and re-run."
  export NAMESPACE GW_NAME GW_NAMESPACE DB_USER WB_HOST CONNECT_HOST PM_HOST
  for p in ${PRODUCTS}; do
    envsubst '${NAMESPACE} ${GW_NAME} ${GW_NAMESPACE} ${SQL_IP} ${DB_USER} ${WB_HOST} ${CONNECT_HOST} ${PM_HOST}' \
      < "${ROOT}/values/$(file_of "$p").yaml" > "${RENDER_DIR}/$(file_of "$p")-values.yaml"
  done
}

helm_repo() {
  helm repo add rstudio https://helm.rstudio.com >/dev/null 2>&1 || true
  helm repo update rstudio >/dev/null
}

# For review: the filled-in values and the Kubernetes objects they produce. No cluster changes.
step_render() {
  if ( lookup_infra ) >/dev/null 2>&1; then lookup_infra
  else
    echo "    infrastructure not up: rendering with placeholder IPs"
    SQL_IP=10.0.0.10 GW_IP=10.0.0.20 NFS_IP=10.0.0.30; export SQL_IP GW_IP NFS_IP
  fi
  render_values; helm_repo
  for p in ${PRODUCTS}; do
    helm template "$(release_of "$p")" "$(chart_of "$p")" --version "$(version_of "$p")" -n "${NAMESPACE}" \
      -f "${RENDER_DIR}/$(file_of "$p")-values.yaml" > "${RENDER_DIR}/$(file_of "$p")-manifest.yaml"
    echo "    rendered/$(file_of "$p")-values.yaml, rendered/$(file_of "$p")-manifest.yaml ($(grep -c '^kind:' "${RENDER_DIR}/$(file_of "$p")-manifest.yaml") objects)"
  done
}

step_install() {
  require_cluster; lookup_infra; render_values; helm_repo
  for p in ${PRODUCTS}; do
    log "$(file_of "$p") ($(chart_of "$p") $(version_of "$p"))"
    H upgrade --install "$(release_of "$p")" "$(chart_of "$p")" --version "$(version_of "$p")" \
      -f "${RENDER_DIR}/$(file_of "$p")-values.yaml" --wait --timeout 15m
  done

  step_status
  cat <<EOF

Internal URLs (resolve only inside the VPC; test with ./scripts/deploy.sh smoke):
  http://${WB_HOST}   http://${CONNECT_HOST}   http://${PM_HOST}

From your laptop, run ./scripts/deploy.sh forward and open:
  Workbench:       http://localhost:8787   login: rstudio / $(cat "${SECRETS_DIR}/workbench-user.password")
  Connect:         http://localhost:3939   (password auth; the first account you create is the admin)
  Package Manager: http://localhost:4242
EOF
}

# Package Manager keeps blocklist rules in its database, not in its configuration file, so they are
# created with the rspm CLI. Idempotent: skips a rule whose description already exists.
# With GitOps (no kubectl exec), run the same command from a Job using an API token.
step_pm_policy() {
  require_cluster
  [[ -n "${PM_VULN_RULE}" ]] || { echo "    PM_VULN_RULE empty: no vulnerability blocking"; return 0; }
  log "Package Manager blocklist rule (${PM_VULN_RULE})"
  # Idempotent. If PM_VULN_RULE changed since the last run, the rule that this script created before is
  # deleted, so that the old rule does not keep blocking. Rules that you created yourself are kept.
  K exec deploy/posit-pm-rstudio-pm -c rspm -- sh -c '
    rspm=/opt/rstudio-pm/bin/rspm
    prefix="Block packages with known security vulnerabilities ("
    desc="${prefix}'"${PM_VULN_RULE}"')"
    $rspm list blocklist-rules 2>/dev/null | awk -v p="$prefix" -v d="$desc" "
      /^ID:/ {id=\$2}
      /-- Description:/ {sub(/.*-- Description: /, \"\"); if (index(\$0, p) == 1 && \$0 != d) print id}" |
    while read -r id; do echo "    deleting old rule ${id}"; $rspm delete blocklist-rule --id="${id}"; done
    if $rspm list blocklist-rules 2>/dev/null | grep -qF "$desc"; then echo "    exists: $desc"
    else $rspm create blocklist-rule '"${PM_VULN_RULE}"' --description="$desc"; fi
    $rspm list blocklist-rules'
}

# ------------------------------------------------------------------------------------------------
step_status() {
  require_cluster
  log "Pods";    K get pods -o wide
  log "PVCs";    K get pvc
  log "Routes and policies"; K get httproute,gcpbackendpolicy,healthcheckpolicy 2>/dev/null || true
  log "Gateway"; KC -n "${GW_NAMESPACE}" get gateway 2>/dev/null || echo "    (no Gateway yet: ./scripts/deploy.sh gateway)"
  log "Example governance labels on every pod (blank = missing)"
  K get pods --no-headers \
    -o custom-columns='POD:.metadata.name,TEAM:.metadata.labels.team,COST-CENTER:.metadata.labels.cost-center' 2>/dev/null || true
}

step_warnings() {
  require_cluster
  log "Warning events in ${NAMESPACE} (Autopilot rejections say 'GKE Warden rejected the request')"
  K get events --field-selector type=Warning --sort-by=.lastTimestamp
}

# Calls each product through the INTERNAL load balancer from a throwaway pod, using the private DNS
# names. Expected: Workbench 302 (login page), /health-check 200. Connect 307, /__ping__ 200.
# Package Manager 307, /__ping__ 200.
step_smoke() {
  require_cluster; lookup_infra
  log "Smoke test through the internal Gateway (${GW_IP}) from inside the cluster"
  K delete pod posit-smoke --ignore-not-found --wait=true >/dev/null
  local script urls
  urls="http://${WB_HOST}/ http://${WB_HOST}/health-check http://${CONNECT_HOST}/ http://${CONNECT_HOST}/__ping__ http://${PM_HOST}/ http://${PM_HOST}/__ping__"
  script='for u in '"${urls}"'; do printf "%-48s " "$u"; curl -s -o /dev/null -m 15 -w "%{http_code}  via %{remote_ip}\n" "$u" || echo FAILED; done'
  K run posit-smoke --restart=Never --image=curlimages/curl:8.11.1 \
    --labels=team=example-data-science-team,cost-center=0000 \
    --command -- sh -c "${script}" >/dev/null
  K wait --for=jsonpath='{.status.phase}'=Succeeded pod/posit-smoke --timeout=300s >/dev/null ||
    K wait --for=jsonpath='{.status.phase}'=Failed pod/posit-smoke --timeout=5s >/dev/null || true
  K logs posit-smoke
  K delete pod posit-smoke --ignore-not-found >/dev/null
  echo "    'via ${GW_IP}' = the request went through the internal load balancer."
}

# Port-forwards through the GKE API (authenticated with your gcloud login). Nothing is public.
step_forward() {
  require_cluster
  log "Port-forwarding (Ctrl-C to stop)"
  echo "    Workbench       http://localhost:8787   (rstudio / $(cat "${SECRETS_DIR}/workbench-user.password" 2>/dev/null))"
  echo "    Connect         http://localhost:3939"
  echo "    Package Manager http://localhost:4242"
  # kubectl port-forward pins to one pod and exits when that pod is replaced (helm upgrade,
  # eviction), so each forward runs in a loop and reconnects to the new pod.
  keep_forwarding() { while true; do K port-forward "svc/$1" "$2:80" || true; echo "    [$1] reconnecting..."; sleep 3; done; }
  keep_forwarding posit-workbench-rstudio-workbench 8787 &
  keep_forwarding posit-connect-rstudio-connect 3939 &
  keep_forwarding posit-pm-rstudio-pm 4242 &
  trap 'kill $(jobs -p) 2>/dev/null; pkill -P $$ 2>/dev/null' INT TERM EXIT
  wait
}

step_uninstall() {
  require_cluster
  log "Deleting namespace ${NAMESPACE} (Helm releases, PVCs, routes)"
  for r in posit-workbench posit-connect posit-pm; do H uninstall "$r" --ignore-not-found >/dev/null 2>&1 || true; done
  KC delete namespace "${NAMESPACE}" --ignore-not-found --wait=true --timeout=15m
  KC delete pv posit-workbench-home posit-workbench-shared posit-connect posit-pm --ignore-not-found
  echo "    Filestore data under /${FILESTORE_SHARE} is kept."
}

case "${STEP}" in
  all)       step_bootstrap; step_storage; step_gateway; step_install; step_pm_policy ;;
  bootstrap) step_bootstrap ;;
  storage)   step_storage ;;
  gateway)   step_gateway ;;
  install)   step_install ;;
  pm-policy) step_pm_policy ;;
  smoke)     step_smoke ;;
  forward)   step_forward ;;
  render)    step_render ;;
  status)    step_status ;;
  warnings)  step_warnings ;;
  uninstall) step_uninstall ;;
  *) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
