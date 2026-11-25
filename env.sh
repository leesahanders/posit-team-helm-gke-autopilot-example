# Settings for the whole example. Usually, this is the only file that you edit.
# Every script reads this file. You can also set any value from the environment, for example:
#   PROJECT_ID=my-project NAME_PREFIX=jane-posit ./scripts/infra.sh up

# Optional local overrides (git-ignored): put your own values in env.local.sh, so that this file
# stays unchanged. Example: export PROJECT_ID=my-project NAME_PREFIX=jane-posit
[ -f "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/env.local.sh" ] && source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/env.local.sh"

# --- Project / location (EDIT) ------------------------------------------------
# Defaults to your current gcloud project.
export PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
export REGION="${REGION:-us-central1}"
export ZONE="${ZONE:-us-central1-a}"

# Prefix on every resource, so that you can find and delete them easily. Make it unique to you.
export NAME_PREFIX="${NAME_PREFIX:-posit-gke}"
# Labels on every resource that supports them. Filter billing reports by these.
export RESOURCE_LABELS="${RESOURCE_LABELS:-purpose=posit-gke-example,owner=${USER:-unknown}}"

# --- Licenses (EDIT) ----------------------------------------------------------
# Paths to your Posit license files. They're stored in the cluster as the Secret
# posit-licenses. Do not commit them to git.
export LICENSE_WORKBENCH="${LICENSE_WORKBENCH:-${HOME}/posit-licenses/workbench.lic}"
export LICENSE_CONNECT="${LICENSE_CONNECT:-${HOME}/posit-licenses/connect.lic}"
export LICENSE_PM="${LICENSE_PM:-${HOME}/posit-licenses/package-manager.lic}"

# --- Network ------------------------------------------------------------------
export NETWORK="${NAME_PREFIX}-vpc"
export SUBNET="${NAME_PREFIX}-subnet"
export SUBNET_RANGE="10.20.0.0/20"
# Required by the internal Application Load Balancer (gke-l7-rilb): its proxies run here.
export PROXY_SUBNET="${NAME_PREFIX}-proxy-only"
export PROXY_SUBNET_RANGE="10.20.16.0/23"
# Lets the load balancer's proxies and Google's health checkers reach the pods.
export LB_FIREWALL_RULE="${NAME_PREFIX}-allow-lb"
export HEALTH_CHECK_RANGES="35.191.0.0/16,130.211.0.0/22"

# --- Cluster ------------------------------------------------------------------
# GKE Autopilot (always regional).
export CLUSTER_AUTOPILOT="${NAME_PREFIX}-autopilot"
# Scripts always pass this context explicitly, so they never act on whatever cluster is current.
export KCTX_AUTOPILOT="gke_${PROJECT_ID}_${REGION}_${CLUSTER_AUTOPILOT}"

# --- Cloud SQL (PostgreSQL) ---------------------------------------------------
# Private IP only, reached through a Private Service Connect endpoint in the subnet. (PSC needs no
# Service Networking peering permission, unlike Private Service Access.)
export SQL_INSTANCE="${NAME_PREFIX}-pg"
export SQL_VERSION="POSTGRES_16"
# db-g1-small: shared core, ~50 max connections. db-f1-micro allows ~25, which three products'
# connection pools can exhaust. Use a dedicated / HA tier for production.
export SQL_TIER="${SQL_TIER:-db-g1-small}"
export SQL_PSC_ADDRESS="${NAME_PREFIX}-pg-psc-ip"
export SQL_PSC_ENDPOINT="${NAME_PREFIX}-pg-psc"
# One user and one database per product (production: one user per product, too).
export DB_USER="posit"
export DB_NAMES="workbench connect packagemanager"

# --- Filestore (NFS) ----------------------------------------------------------
# One instance, one folder per product, static PersistentVolumes (k8s/storage.yaml.tpl).
# Basic tier is Posit's primary recommendation on GCP (lower latency than Zonal/Enterprise).
# Basic HDD 1 TiB is the cheapest (~$0.22/hr). Basic SSD (2.5 TiB minimum, ~$1.05/hr) is faster for
# package installs: FILESTORE_TIER=BASIC_SSD FILESTORE_CAPACITY=2.5TiB.
# Basic tiers create a whole instance per PVC through a StorageClass, hence static PVs.
export FILESTORE_INSTANCE="${NAME_PREFIX}-nfs"
export FILESTORE_TIER="${FILESTORE_TIER:-BASIC_HDD}"
export FILESTORE_CAPACITY="${FILESTORE_CAPACITY:-1TiB}"
export FILESTORE_LOCATION="${FILESTORE_LOCATION:-${ZONE}}"   # Basic/Zonal: a zone. Regional/Enterprise: a region.
export FILESTORE_SHARE="posit"

# --- Gateway (ingress) and private DNS ----------------------------------------
# Internal-only regional Application Load Balancer. No public IP: reachable only inside the VPC.
# Browse with ./scripts/deploy.sh forward (kubectl port-forward).
export GATEWAY_CLASS="gke-l7-rilb"
export GW_IP_NAME="${NAME_PREFIX}-gw-ip"          # regional internal address in ${SUBNET}
# The shared Gateway is in its own namespace, as a platform team's Gateway usually is. The charts attach
# HTTPRoutes to it from ${NAMESPACE}.
export GW_NAME="shared-gateway"
export GW_NAMESPACE="gateway-infra"
# Cloud DNS private zone, visible only to ${NETWORK} (pods resolve it too).
export DNS_ZONE="${NAME_PREFIX}-zone"
export DNS_DOMAIN="${DNS_DOMAIN:-posit.internal}"
export WB_HOST="workbench.${DNS_DOMAIN}"
export CONNECT_HOST="connect.${DNS_DOMAIN}"
export PM_HOST="packagemanager.${DNS_DOMAIN}"

# --- Kubernetes / Posit -------------------------------------------------------
export NAMESPACE="posit"
# Posit's Helm charts (https://helm.rstudio.com), all appVersion 2026.10.0. Bumping a chart
# version also changes the product version. When you do this, update the image tags in values/.
export WORKBENCH_CHART_VERSION="0.22.7"
export CONNECT_CHART_VERSION="0.21.4"
export PM_CHART_VERSION="0.20.7"

# Generated passwords and keys (git-ignored). Keep this folder: Workbench's keys must stay stable.
export REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SECRETS_DIR="${REPO_DIR}/.secrets"
