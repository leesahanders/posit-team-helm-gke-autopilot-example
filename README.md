# Posit Team on GKE Autopilot: a working example

Posit Workbench, Connect and Package Manager on **Google Kubernetes Engine (Autopilot)**, deployed with Posit's own Helm charts. Everything is scripted: one command builds the Google Cloud infrastructure, one deploys the products, one tears it down.

Posit doesn't publish a GKE reference architecture, so this is a tested starting point. It runs out of the box, and every non-obvious setting has a comment explaining why it's there.

- **Products:** Workbench 2026.10.0, Connect 2026.10.0, Package Manager 2026.10.0 (charts `rstudio-workbench` 0.22.7, `rstudio-connect` 0.21.4, `rstudio-pm` 0.20.7).
- **Kubernetes-native:** Workbench sessions and Connect content each run in their own pods (Job Launcher / off-host execution). No privileged containers.
- **Private:** an internal-only load balancer, private DNS, a private-IP database. Nothing is exposed to the internet; you browse through `kubectl port-forward`.

## Architecture

```
                         your laptop
                              │  kubectl port-forward (through the GKE API, your gcloud login)
┌─────────────────────────────┼──────────────────────────── VPC ───────────────────────────────┐
│  GKE Autopilot cluster      ▼                                                                │
│  ┌──────────────── namespace posit ─────────────────┐   ┌─ namespace gateway-infra ─┐        │
│  │ Workbench ── session pods (RStudio, Positron,    │   │ shared Gateway            │        │
│  │              VS Code, Jupyter)                   │◄──┤ gke-l7-rilb (internal LB) │◄── *.posit.internal
│  │ Connect ──── content pods (Shiny, Quarto, APIs)  │   └───────────────────────────┘   (Cloud DNS private zone)
│  │ Package Manager (CRAN + PyPI mirror)             │                                            │
│  └────────┬───────────────────────┬─────────────────┘                                            │
│           │ NFS                   │ Postgres                                                     │
│   Filestore (Basic)       Cloud SQL (Private Service Connect endpoint)                           │
└──────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## What's in this repo

```
env.sh                     the only file you edit: project, region, name prefix, license paths
values/                    ONE complete Helm values file per product (everything we change from the
  workbench.yaml             chart defaults, with comments). ${VARIABLES} are filled in from env.sh.
  connect.yaml
  package-manager.yaml
k8s/
  gateway.yaml.tpl         the shared internal Gateway
  storage.yaml.tpl         Filestore PersistentVolumes + a job that creates each product's folder
scripts/
  infra.sh                 gcloud: VPC, Cloud SQL, Filestore, Autopilot cluster, private DNS (up / down / status)
  deploy.sh                Secrets, storage, Gateway, Helm installs, smoke test, port-forward
  install-gcloud.sh        installs gcloud + the GKE auth plugin (Ubuntu / Debian / WSL)
docs/
  autopilot-gotchas.md     why each non-obvious setting exists, alternatives, production checklist
  troubleshooting.md       symptom -> cause -> fix
suggestions.md             improvements we'd suggest to Posit's charts, images and docs
```

## Prerequisites

- **Tools:** `gcloud` with `gke-gcloud-auth-plugin` (`bash scripts/install-gcloud.sh`), `kubectl`, `helm` 3, `openssl`, `envsubst` (gettext), `python3` with PyYAML.
- **A Google Cloud project with billing**, and permission to create VPCs, subnets, firewall rules, internal addresses and forwarding rules, Cloud SQL, Filestore, GKE clusters and Cloud DNS zones, and to enable APIs. Private Service Access permissions are *not* needed (Cloud SQL uses Private Service Connect).
- **Posit licenses** for Workbench, Connect and Package Manager. Package Manager's vulnerability blocking needs its Enhanced or Advanced tier (or set `PM_VULN_RULE=""` to skip it).

## Quick start

```bash
gcloud auth login
gcloud config set project <your-project>

# 1. Edit env.sh: at least NAME_PREFIX (make it unique) and the three LICENSE_* paths.

# 2. Infrastructure (~25 minutes)
./scripts/infra.sh prereqs     # checks tools and login, enables the APIs
./scripts/infra.sh up          # VPC, Cloud SQL, Filestore, Autopilot cluster, private DNS

# 3. Posit products (~15 minutes)
./scripts/deploy.sh all        # Secrets, storage, Gateway, Package Manager -> Connect -> Workbench

# 4. Check the internal load balancer (new routes can take ~10 minutes to work everywhere)
./scripts/deploy.sh smoke

# 5. Browse
./scripts/deploy.sh forward    # Ctrl-C to stop
```

| Product | URL | Login |
|---|---|---|
| Workbench | http://localhost:8787 | `rstudio` / the password in `.secrets/workbench-user.password` |
| Connect | http://localhost:3939 | Click **Sign up**: the first account becomes the admin |
| Package Manager | http://localhost:4242 | No login |

Inside the VPC (and from pods) the products are also at `http://workbench.posit.internal`, `http://connect.posit.internal` and `http://packagemanager.posit.internal` through the internal load balancer.

**Things to try:** start RStudio and Positron sessions; create a project; `install.packages("shiny")` (watch it come from the in-cluster Package Manager as a binary); run a Shiny app; publish it to Connect from RStudio; deploy Connect's gallery examples.

## Cost and teardown

Roughly **$0.50–0.80 per hour** while running in us-central1 (Filestore Basic HDD 1 TiB ≈ $0.22, Autopilot pods, Cloud SQL `db-g1-small`, the internal load balancer). Check the [pricing calculator](https://cloud.google.com/products/calculator) for your region.

```bash
./scripts/infra.sh down           # deletes the cluster and Filestore, drops the databases, stops Cloud SQL
./scripts/infra.sh status         # always confirm afterwards
./scripts/infra.sh teardown all   # deletes everything, including Cloud SQL and the network
```

`down` leaves about $0.02/hr (stopped Cloud SQL storage, a forwarding rule, a DNS zone) and makes the next `up` faster. `teardown all` removes everything; a deleted Cloud SQL instance's name can't be reused for about a week, so change `NAME_PREFIX` if you rebuild sooner. After `down`, `up` + `deploy.sh all` rebuilds from scratch: content, home directories and synced packages don't survive it.

If your Google login expires (it may, daily), the scripts stop and say so. Log in again and re-run.

## Adapting it

- **Single sign-on:** commented SAML blocks in `values/workbench.yaml` and `values/connect.yaml` replace the local test user and Connect's password login.
- **Private registry:** change each `image.repository` (and add `imagePullSecrets` unless you use Artifact Registry in the same project). Keep the upstream tags.
- **Governance labels:** the `team` / `cost-center` labels are examples. Replace them with yours in all the places they appear in `values/`: server pods, Workbench session pods, Connect content pods.
- **Sizes:** session profiles (`launcher.kubernetes.profiles.conf` in `workbench.yaml`), content defaults (`config.Scheduler` in `connect.yaml`), Package Manager `resources`. Before production, see the checklist in [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md).
- **Your own cluster / database / storage:** `values/` and `k8s/` work on any GKE Autopilot cluster with the Gateway API enabled. Skip `scripts/infra.sh`; `deploy.sh` finds the Cloud SQL endpoint, Gateway address and Filestore instance by the names in `env.sh` (see `lookup_infra` in `scripts/deploy.sh` to point it at resources named differently), and expects the database password in `.secrets/db.password`.
- **Vulnerability blocking:** `PM_VULN_RULE=--vulns` (default, strict) or `--min-severity=7.0` (high and critical only). Strict blocking also blocks content that pins old, vulnerable versions.

`./scripts/deploy.sh render` writes the filled-in values and the full Kubernetes manifests to `rendered/` without touching the cluster. Useful for review, or for feeding a GitOps tool.

## Not tested yet

These are mentioned in the docs but haven't been run in this setup: Filestore Enterprise multishare through a StorageClass, Argo CD / Flux deployment, Secret Manager mounting / sync for Posit's secrets, Google-managed Prometheus scraping, PodDisruptionBudgets or grace periods instead of `safe-to-evict`, multiple replicas, HTTPS at the Gateway, and SSO.

## More

- [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md): what's different about Autopilot, storage, images, Gateway API and GitOps, and a production checklist.
- [docs/troubleshooting.md](docs/troubleshooting.md): errors we hit and how to fix them.
- [suggestions.md](suggestions.md): improvements for Posit's charts, images and docs.
- Posit docs: [Helm charts](https://docs.posit.co/helm/), [Workbench Kubernetes](https://docs.posit.co/ide/server-pro/admin/job_launcher/kubernetes_plugin.html), [Connect off-host execution](https://docs.posit.co/connect/admin/), [Package Manager Kubernetes](https://docs.posit.co/rspm/admin/), [storage recommendations](https://docs.posit.co/getting-started/storage.html).
