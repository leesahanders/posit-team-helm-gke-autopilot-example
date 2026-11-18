#!/usr/bin/env bash
# gcloud commands for the GKE infrastructure: network (incl. an internal Gateway
# address, LB firewall rule, and a Cloud DNS private zone), Cloud SQL (Postgres over Private
# Service Connect), Filestore (static NFS storage), and one GKE Autopilot cluster.
# Nothing gets a public IP except the Autopilot nodes' own egress.
#
# Every create step first checks for existing resources, so you can run it again safely.
#
# Usage:
#   ./scripts/infra.sh prereqs              # tools, auth, enable APIs
#   ./scripts/infra.sh up                   # network + database + filestore + cluster (~25 min first time)
#   ./scripts/infra.sh network | database | filestore | cluster
#   ./scripts/infra.sh down                 # delete cluster + Filestore, reset + stop Cloud SQL. Keeps network/IP/DNS.
#   ./scripts/infra.sh status               # what exists, what's billing, leftovers
#   ./scripts/infra.sh teardown all         # delete EVERYTHING, including Cloud SQL and the network

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../env.sh
source "${HERE}/../env.sh"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '    [warn] %s\n' "$*" >&2; }
die()  { printf '\n[error] %s\n' "$*" >&2; exit 1; }
exists() { "$@" >/dev/null 2>&1; }
G() { gcloud --project "${PROJECT_ID}" "$@"; }
KC() { kubectl --context "${KCTX_AUTOPILOT}" "$@"; }

require_project() {
  [[ -n "${PROJECT_ID}" ]] || die "No project set. Run: gcloud config set project <PROJECT_ID>  (or export PROJECT_ID=...)"
  # Posit's Google login expires about daily. Without this check, `down` fails on its first gcloud
  # call and leaves everything running (seen 2026-11-18).
  gcloud auth print-access-token >/dev/null 2>&1 ||
    die "gcloud login expired. In a SEPARATE terminal run: gcloud auth login --no-launch-browser   (then re-run this command)"
}

# Labels are applied in a separate best-effort step so a label-flag mismatch never blocks a create.
label() { "$@" || warn "couldn't apply labels (non-fatal): $*"; }

cluster_exists() { exists G container clusters describe "${CLUSTER_AUTOPILOT}" --region "${REGION}"; }
sql_exists()     { exists G sql instances describe "${SQL_INSTANCE}"; }
fs_exists()      { exists G filestore instances describe "${FILESTORE_INSTANCE}" --zone "${FILESTORE_LOCATION}"; }

confirm() {
  [[ "${ASSUME_YES:-}" == "1" ]] && return 0
  read -r -p "    Type 'delete' to confirm: " answer
  [[ "${answer}" == "delete" ]] || die "Aborted."
}

# ------------------------------------------------------------------------------------------------
cmd_prereqs() {
  log "Checking local tools"
  local missing=0
  for t in gcloud kubectl helm gke-gcloud-auth-plugin openssl envsubst python3; do
    if command -v "$t" >/dev/null 2>&1; then echo "    ok: $t"; else echo "    MISSING: $t"; missing=1; fi
  done
  python3 -c "import yaml" 2>/dev/null && echo "    ok: python3 PyYAML" || { echo "    MISSING: python3 PyYAML (pip install pyyaml / apt install python3-yaml)"; missing=1; }
  [[ $missing -eq 0 ]] || die "Install the missing tools first (gcloud: bash scripts/install-gcloud.sh)."

  log "Checking gcloud auth and project"
  gcloud auth list --filter=status:ACTIVE --format='value(account)' | grep -q . || die "Not logged in. Run: gcloud auth login --no-launch-browser"
  require_project
  echo "    account: $(gcloud config get-value account 2>/dev/null)"
  echo "    project: ${PROJECT_ID}   region: ${REGION}   prefix: ${NAME_PREFIX}"

  log "Enabling required APIs (no-op if already enabled)"
  G services enable \
    compute.googleapis.com container.googleapis.com sqladmin.googleapis.com file.googleapis.com \
    secretmanager.googleapis.com artifactregistry.googleapis.com monitoring.googleapis.com \
    dns.googleapis.com
}

# ------------------------------------------------------------------------------------------------
cmd_network() {
  require_project
  log "VPC ${NETWORK}"
  exists G compute networks describe "${NETWORK}" ||
    G compute networks create "${NETWORK}" --subnet-mode=custom

  log "Subnet ${SUBNET} (${SUBNET_RANGE})"
  exists G compute networks subnets describe "${SUBNET}" --region "${REGION}" ||
    G compute networks subnets create "${SUBNET}" \
      --network "${NETWORK}" --region "${REGION}" --range "${SUBNET_RANGE}" \
      --enable-private-ip-google-access

  log "Proxy-only subnet ${PROXY_SUBNET} (required by the internal gke-l7-rilb Gateway; free)"
  exists G compute networks subnets describe "${PROXY_SUBNET}" --region "${REGION}" ||
    G compute networks subnets create "${PROXY_SUBNET}" \
      --purpose=REGIONAL_MANAGED_PROXY --role=ACTIVE \
      --network "${NETWORK}" --region "${REGION}" --range "${PROXY_SUBNET_RANGE}"

  log "Firewall ${LB_FIREWALL_RULE}: load balancer proxies (${PROXY_SUBNET_RANGE}) + health checks -> pods"
  exists G compute firewall-rules describe "${LB_FIREWALL_RULE}" ||
    G compute firewall-rules create "${LB_FIREWALL_RULE}" --network "${NETWORK}" \
      --direction INGRESS --action ALLOW --rules tcp \
      --source-ranges "${PROXY_SUBNET_RANGE},${HEALTH_CHECK_RANGES}"

  log "Regional INTERNAL address ${GW_IP_NAME} for the Gateway (no public IP)"
  exists G compute addresses describe "${GW_IP_NAME}" --region "${REGION}" ||
    G compute addresses create "${GW_IP_NAME}" --region "${REGION}" --subnet "${SUBNET}" \
      --purpose SHARED_LOADBALANCER_VIP
  local gw_ip; gw_ip="$(gw_ip)"
  echo "    ${GW_IP_NAME}: ${gw_ip}"

  log "Cloud DNS private zone ${DNS_ZONE} (${DNS_DOMAIN}), visible only to ${NETWORK}"
  exists G dns managed-zones describe "${DNS_ZONE}" ||
    G dns managed-zones create "${DNS_ZONE}" --dns-name "${DNS_DOMAIN}." --visibility private \
      --networks "${NETWORK}" --labels "${RESOURCE_LABELS}" \
      --description "Posit GKE private test: Gateway hostnames"
  local h
  for h in "${WB_HOST}" "${CONNECT_HOST}" "${PM_HOST}"; do
    if exists G dns record-sets describe "${h}." --zone "${DNS_ZONE}" --type A; then
      G dns record-sets update "${h}." --zone "${DNS_ZONE}" --type A --ttl 300 --rrdatas "${gw_ip}" >/dev/null
    else
      G dns record-sets create "${h}." --zone "${DNS_ZONE}" --type A --ttl 300 --rrdatas "${gw_ip}" >/dev/null
    fi
    echo "    ${h} -> ${gw_ip}"
  done
}

gw_ip() { G compute addresses describe "${GW_IP_NAME}" --region "${REGION}" --format='value(address)' 2>/dev/null; }

# ------------------------------------------------------------------------------------------------
sql_start() {
  local policy; policy="$(G sql instances describe "${SQL_INSTANCE}" --format='value(settings.activationPolicy)')"
  if [[ "${policy}" != "ALWAYS" ]]; then
    log "Starting Cloud SQL ${SQL_INSTANCE} (was ${policy})"
    G sql instances patch "${SQL_INSTANCE}" --activation-policy=ALWAYS --quiet
  fi
}

# gcloud can report a create failure (e.g. [INTERNAL_ERROR]) while Google keeps creating the
# instance. Wait for the real result. If you delete the instance and try again, Google blocks the
# name for about a week.
sql_wait_for_create() {
  local state i
  warn "Cloud SQL create reported an error; checking whether the instance is still being created"
  for i in $(seq 1 40); do
    state="$(G sql instances describe "${SQL_INSTANCE}" --format='value(state)' 2>/dev/null || true)"
    case "${state}" in
      RUNNABLE) echo "    ${SQL_INSTANCE} is RUNNABLE after all; continuing"; return 0 ;;
      PENDING_CREATE) echo "    still PENDING_CREATE (${i}/40)"; sleep 30 ;;
      *) die "Cloud SQL create failed (state: ${state:-not found}). See the error above." ;;
    esac
  done
  die "Cloud SQL still PENDING_CREATE after 20 minutes. Check: gcloud sql operations list --instance ${SQL_INSTANCE}"
}

sql_stop() {
  sql_exists || return 0
  log "Stopping Cloud SQL ${SQL_INSTANCE} (only its 10 GB of storage bills while stopped)"
  G sql instances patch "${SQL_INSTANCE}" --activation-policy=NEVER --quiet
}

cmd_database() {
  require_project
  mkdir -p "${SECRETS_DIR}" && chmod 700 "${SECRETS_DIR}"

  log "Cloud SQL ${SQL_INSTANCE} (${SQL_VERSION}, ${SQL_TIER}, Private Service Connect only); first create takes ~10 minutes"
  if ! sql_exists; then
    G sql instances create "${SQL_INSTANCE}" \
      --database-version="${SQL_VERSION}" --edition=ENTERPRISE --tier="${SQL_TIER}" \
      --region="${REGION}" --availability-type=zonal \
      --storage-type=SSD --storage-size=10GB --no-storage-auto-increase \
      --enable-private-service-connect --allowed-psc-projects="${PROJECT_ID}" \
      --no-assign-ip ||
      sql_wait_for_create   # seen 2026-11-16: [INTERNAL_ERROR] while the create carried on and succeeded
    label G beta sql instances patch "${SQL_INSTANCE}" --update-labels="${RESOURCE_LABELS}" --quiet
  else
    sql_start
  fi

  log "Private Service Connect endpoint ${SQL_PSC_ENDPOINT} (internal IP in ${SUBNET})"
  local attachment; attachment="$(G sql instances describe "${SQL_INSTANCE}" --format='value(pscServiceAttachmentLink)')"
  [[ -n "${attachment}" ]] || die "Cloud SQL has no PSC service attachment; was it created with --enable-private-service-connect?"
  exists G compute addresses describe "${SQL_PSC_ADDRESS}" --region "${REGION}" ||
    G compute addresses create "${SQL_PSC_ADDRESS}" --region "${REGION}" --subnet "${SUBNET}"
  exists G compute forwarding-rules describe "${SQL_PSC_ENDPOINT}" --region "${REGION}" ||
    G compute forwarding-rules create "${SQL_PSC_ENDPOINT}" --region "${REGION}" \
      --network "${NETWORK}" --address "${SQL_PSC_ADDRESS}" --target-service-attachment "${attachment}"
  echo "    endpoint: $(sql_ip)  status: $(G compute forwarding-rules describe "${SQL_PSC_ENDPOINT}" --region "${REGION}" --format='value(pscConnectionStatus)')"

  # Cloud SQL users created this way are members of cloudsqlsuperuser. Fine for a test.
  local pwfile="${SECRETS_DIR}/db.password"
  [[ -s "${pwfile}" ]] || { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 24 > "${pwfile}"; chmod 600 "${pwfile}"; }
  log "DB user ${DB_USER} (password in ${pwfile})"
  if G sql users list --instance "${SQL_INSTANCE}" --format='value(name)' | grep -qx "${DB_USER}"; then
    G sql users set-password "${DB_USER}" --instance "${SQL_INSTANCE}" --password="$(cat "${pwfile}")"
  else
    G sql users create "${DB_USER}" --instance "${SQL_INSTANCE}" --password="$(cat "${pwfile}")"
  fi

  log "Databases: ${DB_NAMES}"
  for db in ${DB_NAMES}; do
    exists G sql databases describe "${db}" --instance "${SQL_INSTANCE}" ||
      G sql databases create "${db}" --instance "${SQL_INSTANCE}"
  done
}

sql_ip() { G compute addresses describe "${SQL_PSC_ADDRESS}" --region "${REGION}" --format='value(address)' 2>/dev/null; }

# ------------------------------------------------------------------------------------------------
cmd_filestore() {
  require_project
  log "Filestore ${FILESTORE_INSTANCE} (${FILESTORE_TIER}, ${FILESTORE_CAPACITY}, ${FILESTORE_LOCATION}, DIRECT_PEERING); create takes ~5-10 minutes"
  echo "    Bills by the hour from creation until deletion. ./scripts/infra.sh down deletes it."
  if ! fs_exists; then
    G filestore instances create "${FILESTORE_INSTANCE}" \
      --zone="${FILESTORE_LOCATION}" --tier="${FILESTORE_TIER}" \
      --file-share=name="${FILESTORE_SHARE}",capacity="${FILESTORE_CAPACITY}" \
      --network=name="${NETWORK}" \
      --labels="${RESOURCE_LABELS}" ||
      die "Filestore create failed (${FILESTORE_TIER} ${FILESTORE_CAPACITY} in ${FILESTORE_LOCATION}). Check the error above."
  fi
  # Filestore defaults to NO_ROOT_SQUASH, which the nfs-init job in deploy.sh relies on to chown directories.
  echo "    NFS: $(G filestore instances describe "${FILESTORE_INSTANCE}" --zone "${FILESTORE_LOCATION}" --format='value(networks[0].ipAddresses[0])'):/${FILESTORE_SHARE}"
}

# ------------------------------------------------------------------------------------------------
cmd_cluster() {
  require_project
  log "Autopilot cluster ${CLUSTER_AUTOPILOT} (regional ${REGION}); create takes ~10 minutes"
  if ! cluster_exists; then
    # Autopilot already runs Dataplane V2, Workload Identity, the Filestore CSI driver, and
    # Google-managed Prometheus collection.
    # --enable-secret-manager: the managed Secrets Store CSI provider. It MOUNTS secrets as files.
    #   It does not sync to Kubernetes Secrets.
    # --enable-secret-sync: Secret Manager's sync feature (GKE 1.33+), which creates native
    #   Kubernetes Secrets from SecretSync objects. Needed for Workbench's keys under Argo CD.
    G container clusters create-auto "${CLUSTER_AUTOPILOT}" \
      --region "${REGION}" --network "${NETWORK}" --subnetwork "${SUBNET}" \
      --release-channel=regular \
      --enable-secret-manager --enable-secret-sync
  fi
  # Idempotent: turns sync on for existing clusters too.
  if [[ "$(G container clusters describe "${CLUSTER_AUTOPILOT}" --region "${REGION}" --format='value(secretSyncConfig.enabled)' 2>/dev/null)" != "True" ]]; then
    log "Enabling Secret Manager sync to Kubernetes Secrets"
    G container clusters update "${CLUSTER_AUTOPILOT}" --region "${REGION}" --enable-secret-sync --quiet ||
      warn "couldn't enable secret sync"
  fi
  G container clusters update "${CLUSTER_AUTOPILOT}" --region "${REGION}" --gateway-api=standard --quiet ||
    warn "gateway-api update returned non-zero (often means it was already enabled)"
  label G container clusters update "${CLUSTER_AUTOPILOT}" --region "${REGION}" --update-labels="${RESOURCE_LABELS}" --quiet
  G container clusters get-credentials "${CLUSTER_AUTOPILOT}" --region "${REGION}"
  echo "    kube context: ${KCTX_AUTOPILOT}"
}

# ------------------------------------------------------------------------------------------------
# Removes everything Posit created in the cluster, and waits for any PersistentVolumes (and any
# Filestore instances a CSI StorageClass created) to be deleted. Must run BEFORE the cluster is deleted, or dynamically
# provisioned Filestore instances are orphaned and keep billing.
cluster_cleanup() {
  cluster_exists || return 0
  G container clusters get-credentials "${CLUSTER_AUTOPILOT}" --region "${REGION}" >/dev/null 2>&1 || true
  log "Deleting Gateways (otherwise their load balancers can outlive the cluster)"
  KC delete gateway --all -A --ignore-not-found --wait=true || warn "couldn't delete Gateways"
  log "Deleting namespace ${NAMESPACE} (Helm releases, PVCs)"
  KC delete namespace "${NAMESPACE}" --ignore-not-found --wait=true --timeout=15m || warn "namespace delete timed out"
  log "Deleting static PVs and waiting for dynamically provisioned PVs (and their Filestore shares) to go"
  KC get pv -o name | grep -E "persistentvolume/posit-" | xargs -r kubectl --context "${KCTX_AUTOPILOT}" delete --wait=true || true
  local i
  for i in $(seq 1 60); do
    [[ -z "$(KC get pv -o name 2>/dev/null)" ]] && break
    echo "    waiting for PVs: $(KC get pv --no-headers 2>/dev/null | wc -l) left"; sleep 20
  done
  [[ -z "$(KC get pv -o name 2>/dev/null)" ]] || warn "PVs still present; check for orphaned Filestore after deletion (status)"
}

cmd_down() {
  require_project
  log "DOWN: delete the cluster and Filestore, reset + stop Cloud SQL. Keeps network, Gateway IP, and the PSC endpoint."
  confirm
  cluster_cleanup
  if cluster_exists; then
    log "Deleting cluster ${CLUSTER_AUTOPILOT}"
    G container clusters delete "${CLUSTER_AUTOPILOT}" --region "${REGION}" --quiet
  fi
  if fs_exists; then
    log "Deleting Filestore ${FILESTORE_INSTANCE}"
    G filestore instances delete "${FILESTORE_INSTANCE}" --zone "${FILESTORE_LOCATION}" --quiet
  fi
  if sql_exists; then
    # The Filestore data is gone, so drop the databases too. If not, Connect and PM point to content
    # and packages that no longer exist. 'up' recreates them empty.
    sql_start
    log "Dropping databases so the next 'up' starts clean"
    for db in ${DB_NAMES}; do
      G sql databases delete "${db}" --instance "${SQL_INSTANCE}" --quiet 2>/dev/null || true
    done
    sql_stop
  fi
  cmd_status
}

# ------------------------------------------------------------------------------------------------
cmd_status() {
  require_project
  log "Cluster"
  G container clusters list --filter="name~^${NAME_PREFIX}" --format='table(name,location,status,currentMasterVersion,autopilot.enabled)'
  log "Cloud SQL"
  G sql instances list --filter="name~^${NAME_PREFIX}" --format='table(name,databaseVersion,settings.tier,settings.activationPolicy,state)'
  echo "    PSC endpoint IP: $(sql_ip || true)"
  log "Filestore"
  G filestore instances list --filter="name~${NAME_PREFIX}" \
    --format='table(name.basename(),tier,name.segment(3):label=LOCATION,fileShares[0].capacityGb,state)' 2>/dev/null
  log "Private DNS"
  G dns record-sets list --zone "${DNS_ZONE}" --filter="type=A" --format='table(name,rrdatas[0]:label=IP)' 2>/dev/null || echo "    (no zone)"
  log "Addresses / forwarding rules (small hourly charges)"
  G compute addresses list --filter="name~^${NAME_PREFIX}" --format='table(name,address,addressType,status)'
  G compute forwarding-rules list --filter="name~^${NAME_PREFIX}" --format='table(name,IPAddress,region.basename())'
  log "Network"
  G compute networks list --filter="name~^${NAME_PREFIX}" --format='table(name)'
  G compute networks peerings list --network "${NETWORK}" --format='table(peerings[].name)' 2>/dev/null || true
}

# ------------------------------------------------------------------------------------------------
cmd_teardown() {
  require_project
  [[ "${1:-}" == "all" ]] || die "teardown needs 'all'. For day-to-day use 'down'."
  log "TEARDOWN ALL: cluster, Filestore, Cloud SQL, PSC endpoint, Gateway IP, DNS zone, firewall, subnets, VPC"
  echo "    Note: a deleted Cloud SQL instance name can't be reused for about a week. Change SQL_INSTANCE in env.sh if you rebuild sooner."
  confirm
  cluster_cleanup
  cluster_exists && G container clusters delete "${CLUSTER_AUTOPILOT}" --region "${REGION}" --quiet
  fs_exists && G filestore instances delete "${FILESTORE_INSTANCE}" --zone "${FILESTORE_LOCATION}" --quiet
  G compute forwarding-rules delete "${SQL_PSC_ENDPOINT}" --region "${REGION}" --quiet 2>/dev/null || true
  G compute addresses delete "${SQL_PSC_ADDRESS}" --region "${REGION}" --quiet 2>/dev/null || true
  sql_exists && G sql instances delete "${SQL_INSTANCE}" --quiet
  G compute addresses delete "${GW_IP_NAME}" --region "${REGION}" --quiet 2>/dev/null || true
  if exists G dns managed-zones describe "${DNS_ZONE}"; then
    for h in "${WB_HOST}" "${CONNECT_HOST}" "${PM_HOST}"; do
      G dns record-sets delete "${h}." --zone "${DNS_ZONE}" --type A --quiet 2>/dev/null || true
    done
    G dns managed-zones delete "${DNS_ZONE}" --quiet || warn "DNS zone delete failed"
  fi
  G compute firewall-rules delete "${LB_FIREWALL_RULE}" --quiet 2>/dev/null || true
  # Filestore DIRECT_PEERING leaves a VPC peering. Remove it, so that the VPC can be deleted.
  for p in $(G compute networks peerings list --network "${NETWORK}" --format='value(peerings[].name)' 2>/dev/null | tr ';' ' '); do
    G compute networks peerings delete "$p" --network "${NETWORK}" --quiet || true
  done
  G compute networks subnets delete "${PROXY_SUBNET}" "${SUBNET}" --region "${REGION}" --quiet 2>/dev/null || true
  G compute networks delete "${NETWORK}" --quiet || warn "VPC delete failed; something still uses it (see status)"
  cmd_status
}

# ------------------------------------------------------------------------------------------------
main() {
  local cmd="${1:-}"; shift || true
  case "${cmd}" in
    prereqs)   cmd_prereqs ;;
    network)   cmd_network ;;
    database)  cmd_database ;;
    filestore) cmd_filestore ;;
    cluster)   cmd_cluster ;;
    up)        cmd_network; cmd_database; cmd_filestore; cmd_cluster; cmd_status ;;
    down)      cmd_down ;;
    status)    cmd_status ;;
    teardown)  cmd_teardown "$@" ;;
    *) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 1 ;;
  esac
}
main "$@"
