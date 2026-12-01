#!/usr/bin/env bash
# Installs Argo CD in the test cluster and lets it deploy the three products, in place of
# `./scripts/deploy.sh install`. Use it to test the argocd/ examples.
#
# The example Applications in argocd/applications/ read the values from YOUR git repository.
# This test has no git server, so it applies the same Applications with the values inline
# (spec.source.helm.valuesObject): the same chart, the same values, rendered and synced by Argo CD.
#
# Order:
#   ./scripts/infra.sh up
#   ./scripts/deploy.sh bootstrap && ./scripts/deploy.sh storage && ./scripts/deploy.sh gateway
#   ./scripts/argocd.sh install      # Argo CD into namespace argocd
#   ./scripts/argocd.sh apply        # Package Manager -> Connect -> Workbench, each synced and healthy
#   ./scripts/deploy.sh pm-policy && ./scripts/deploy.sh smoke && ./scripts/deploy.sh forward
#
# Other steps:
#   ./scripts/argocd.sh status       # sync and health of each Application
#   ./scripts/argocd.sh ui           # port-forward the Argo CD UI to https://localhost:8080
#   ./scripts/argocd.sh remove       # delete the Applications (and their resources), keep Argo CD
#   ./scripts/argocd.sh uninstall    # remove the Applications and Argo CD
#   ./scripts/argocd.sh wrapper      # install the optional wrapper chart with Helm (after `remove`)
#   ./scripts/argocd.sh wrapper-remove

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=../env.sh
source "${ROOT}/env.sh"

log() { printf '\n==> %s\n' "$*"; }
die() { printf '\n[error] %s\n' "$*" >&2; exit 1; }

ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.3}"
KC() { kubectl --context "${KCTX_AUTOPILOT}" "$@"; }
A()  { KC -n argocd "$@"; }
RENDER_DIR="${ROOT}/rendered"
APPS="package-manager connect workbench"   # sync order

step_install() {
  log "Argo CD ${ARGOCD_VERSION} into namespace argocd"
  KC create namespace argocd --dry-run=client -o yaml | KC apply -f -
  # Server-side apply: the Argo CD CRDs are too large for a client-side apply annotation.
  A apply --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
  log "Waiting for Argo CD to be ready (Autopilot may add a node first)"
  for d in argocd-server argocd-repo-server argocd-redis argocd-applicationset-controller argocd-dex-server; do
    A rollout status "deploy/${d}" --timeout=600s
  done
  A rollout status statefulset/argocd-application-controller --timeout=600s
}

# Builds a test Application from argocd/applications/<app>.yaml: keeps the chart source, removes
# the git values source, and puts the rendered values inline.
build_app() {
  python3 -I - "${ROOT}/argocd/applications/$1.yaml" "${RENDER_DIR}/$1-values.yaml" <<'PY'
import sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
values = yaml.safe_load(open(sys.argv[2]))
chart = next(s for s in app["spec"]["sources"] if "chart" in s)
helm = chart.setdefault("helm", {})
helm.pop("valueFiles", None)
helm["valuesObject"] = values
app["spec"].pop("sources")
app["spec"]["source"] = chart
yaml.safe_dump(app, sys.stdout, sort_keys=False)
PY
}

wait_app() {  # wait_app <name>: until Synced and Healthy
  local name="$1" i sync health
  for i in $(seq 1 90); do
    sync="$(A get application "${name}" -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
    health="$(A get application "${name}" -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
    echo "    ${name}: sync=${sync:-?} health=${health:-?}"
    [[ "${sync}" == "Synced" && "${health}" == "Healthy" ]] && return 0
    sleep 20
  done
  A get application "${name}" -o jsonpath='{.status.conditions}{"\n"}{.status.operationState.message}{"\n"}'
  die "${name} did not become Synced and Healthy"
}

step_apply() {
  KC get namespace argocd >/dev/null 2>&1 || die "Argo CD isn't installed. Run ./scripts/argocd.sh install"
  log "Rendering values (./scripts/deploy.sh render)"
  "${HERE}/deploy.sh" render
  for a in ${APPS}; do
    local name; name="$(python3 -I -c "import yaml,sys; print(yaml.safe_load(open(sys.argv[1]))['metadata']['name'])" "${ROOT}/argocd/applications/${a}.yaml")"
    log "Application ${name}"
    build_app "${a}" > "${RENDER_DIR}/application-${a}.yaml"
    A apply -f "${RENDER_DIR}/application-${a}.yaml"
    wait_app "${name}"
  done
}

step_status() {
  A get applications -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision' 2>/dev/null ||
    echo "    (no Applications)"
}

step_ui() {
  log "Argo CD UI: https://localhost:8080 (self-signed certificate), user admin, password:"
  A get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
  A port-forward svc/argocd-server 8080:443
}

step_remove() {
  log "Deleting the Applications (the finalizer deletes their resources)"
  for a in workbench connect package-manager; do
    A delete application "posit-${a}" --ignore-not-found --wait=true --timeout=10m || true
  done
}

# The wrapper chart, installed with Helm. Use it only after `remove`: the two options create
# objects with the same names, and the Deployment selectors differ.
step_wrapper() {
  KC -n argocd get application posit-workbench >/dev/null 2>&1 && die "Run ./scripts/argocd.sh remove first"
  log "Wrapper chart posit-team"
  helm repo add rstudio https://helm.rstudio.com >/dev/null 2>&1 || true
  helm dependency build "${ROOT}/argocd/wrapper" >/dev/null
  "${HERE}/deploy.sh" render >/dev/null   # looks up the IPs and checks the values files
  SQL_IP="$(gcloud compute addresses describe "${SQL_PSC_ADDRESS}" --region "${REGION}" --project "${PROJECT_ID}" --format='value(address)')"
  export SQL_IP NAMESPACE GW_NAME GW_NAMESPACE DB_USER WB_HOST CONNECT_HOST PM_HOST
  envsubst '${NAMESPACE} ${GW_NAME} ${GW_NAMESPACE} ${SQL_IP} ${DB_USER} ${WB_HOST} ${CONNECT_HOST} ${PM_HOST}' \
    < "${ROOT}/argocd/wrapper/values.yaml" > "${RENDER_DIR}/wrapper-values.yaml"
  # The charts mark their PersistentVolumeClaims "helm.sh/resource-policy: keep", and Argo CD respects
  # that: after `remove`, the claims (and the data) stay. Hand them over to the new Helm release, so
  # that Helm can take them over instead of failing with "invalid ownership metadata".
  local pvc
  for pvc in $(KC -n "${NAMESPACE}" get pvc -o name); do
    KC -n "${NAMESPACE}" annotate "${pvc}" --overwrite meta.helm.sh/release-name=posit-team \
      meta.helm.sh/release-namespace="${NAMESPACE}" argocd.argoproj.io/tracking-id- >/dev/null
    KC -n "${NAMESPACE}" label "${pvc}" --overwrite app.kubernetes.io/managed-by=Helm >/dev/null
  done
  helm --kube-context "${KCTX_AUTOPILOT}" -n "${NAMESPACE}" upgrade --install posit-team "${ROOT}/argocd/wrapper" \
    -f "${RENDER_DIR}/wrapper-values.yaml" --wait --timeout 20m
}

case "${1:-}" in
  install)   step_install ;;
  apply)     step_apply ;;
  status)    step_status ;;
  ui)        step_ui ;;
  remove)    step_remove ;;
  uninstall) step_remove; KC delete namespace argocd --ignore-not-found --wait=true --timeout=10m ;;
  wrapper)   step_wrapper ;;
  wrapper-remove) helm --kube-context "${KCTX_AUTOPILOT}" -n "${NAMESPACE}" uninstall posit-team --wait ;;
  *) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"; exit 1 ;;
esac
