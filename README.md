# Posit Team on GKE Autopilot: a working example

This repository runs Posit Workbench, Connect, and Package Manager on Google Kubernetes Engine (GKE) Autopilot. It uses Posit's own Helm charts. Scripts do all the work: one command builds the Google Cloud infrastructure, one installs the products, and one removes everything.

Posit does not publish a GKE reference architecture. This repository gives you a tested starting point. It works without changes, and each unusual setting has a comment that explains why it is there.

What you get:

- Workbench 2026.10.0, Connect 2026.10.0, and Package Manager 2026.10.0. The chart versions are `rstudio-workbench` 0.22.7, `rstudio-connect` 0.21.4, and `rstudio-pm` 0.20.7.
- Each Workbench session and each piece of Connect content runs in its own pod. No container needs privileged mode.
- A private setup: an internal load balancer, private DNS, and a database with a private IP address only. Nothing is open to the internet. You open the products in your browser through `kubectl port-forward`.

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

## Files in this repository

```
env.sh                     the only file you edit: project, region, name prefix, license paths
                           (or put your values in env.local.sh, which git ignores)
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
  argocd.sh                installs Argo CD in the test cluster and deploys with it (see argocd/)
argocd/
  applications/            one Argo CD Application for each product, and an app-of-apps (root.yaml)
  wrapper/                 optional: one chart with the three Posit charts as dependencies
  README.md                how to use each option, chart mirroring, required labels
docs/
  autopilot-gotchas.md     why each non-obvious setting exists, alternatives, production checklist
  troubleshooting.md       symptom -> cause -> fix
suggestions.md             improvements we'd suggest to Posit's charts, images and docs
```

## What you need first

- Tools: `gcloud` with `gke-gcloud-auth-plugin` (install them with `bash scripts/install-gcloud.sh`), `kubectl`, `helm` 3, `openssl`, `envsubst` (from gettext), and `python3` with PyYAML.
- A Google Cloud project with billing. Your account must be able to create VPCs, subnets, firewall rules, internal addresses, forwarding rules, Cloud SQL, Filestore, GKE clusters, and Cloud DNS zones, and to turn on APIs. You do not need Private Service Access permissions, because Cloud SQL uses Private Service Connect.
- Posit licenses for Workbench, Connect, and Package Manager. Vulnerability blocking in Package Manager needs the Enhanced or Advanced tier. To skip it, set `PM_VULN_RULE=""`.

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

When `forward` runs, open the products here:

| Product | URL | Login |
|---|---|---|
| Workbench | http://localhost:8787 | User `rstudio`. The password is in `.secrets/workbench-user.password`. |
| Connect | http://localhost:3939 | Click Sign up. The first account becomes the administrator. |
| Package Manager | http://localhost:4242 | No login |

Inside the VPC, and from pods, the products are also at `http://workbench.posit.internal`, `http://connect.posit.internal`, and `http://packagemanager.posit.internal`. These addresses go through the internal load balancer.

Things to try:

- Start an RStudio session and a Positron session.
- Create a project.
- Run `install.packages("shiny")`. The package comes from Package Manager in the cluster, as a binary.
- Run a Shiny app, and publish it to Connect from RStudio.
- Deploy the gallery examples in Connect.

## Cost and removal

In us-central1, the setup costs about $0.50 to $0.80 per hour while it runs. The main costs are Filestore Basic HDD 1 TiB (about $0.22 per hour), the Autopilot pods, Cloud SQL `db-g1-small`, and the internal load balancer. For your region, use the [pricing calculator](https://cloud.google.com/products/calculator).

```bash
./scripts/infra.sh down           # deletes the cluster and Filestore, drops the databases, stops Cloud SQL
./scripts/infra.sh status         # always confirm afterwards
./scripts/infra.sh teardown all   # deletes everything, including Cloud SQL and the network
```

After `down`, about $0.02 per hour stays: the storage of the stopped Cloud SQL instance, one forwarding rule, and one DNS zone. The next `up` is faster. To remove everything, use `teardown all`. Google does not let you use the name of a deleted Cloud SQL instance again for about a week. If you build again before then, change `NAME_PREFIX`.

The commands `up` and `deploy.sh all` build everything again after `down`. Connect content, home directories, and synced packages do not survive.

Your Google login can expire, sometimes daily. If it does, the scripts stop and tell you. Log in again and run the command again.

## How to change the setup

- Single sign-on: `values/workbench.yaml` and `values/connect.yaml` have SAML settings in comments. Use them in place of the local test user and the Connect password login.
- Private registry: change each `image.repository`, and keep the upstream tags. Add `imagePullSecrets`, unless you use Artifact Registry in the same project.
- Labels: the `team` and `cost-center` labels are examples. Replace them with your own in each place in `values/`: the server pods, the Workbench session Jobs, Pods, and Services, and the Connect content Jobs, Pods, and Services. The released charts cannot label their Deployments and Services. If your cluster requires that, read "Labels and permissions" in [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md) first.
- Sizes: session sizes are in `launcher.kubernetes.profiles.conf` in `workbench.yaml`. Content sizes are in `config.Scheduler` in `connect.yaml`. Package Manager uses `resources`. Before you go to production, read the checklist in [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md).
- Your own cluster, database, or storage: `values/` and `k8s/` work on any GKE Autopilot cluster with Gateway API turned on. Skip `scripts/infra.sh`. The `deploy.sh` script finds the Cloud SQL endpoint, the Gateway address, and the Filestore instance by the names in `env.sh`. If your resources have other names, change `lookup_infra` in `scripts/deploy.sh`. The script expects the database password in `.secrets/db.password`.
- Vulnerability blocking: `PM_VULN_RULE=--min-severity=7.0` (the default) blocks package versions with a high or critical vulnerability. `--vulns` blocks every version with any known vulnerability, even a low one. That is stricter, but it also blocks content that asks for old versions, for example Connect gallery examples and extensions. To change the rule on a running setup, set `PM_VULN_RULE` and run `./scripts/deploy.sh pm-policy` again: it replaces the rule that it created before.

The command `./scripts/deploy.sh render` writes the completed values and all Kubernetes objects to `rendered/`. It does not change the cluster. Use it to review the setup, or as input for a GitOps tool.

## Running more than one environment

Use one copy (clone) of this repository for each environment. Each copy keeps its own passwords and keys in `.secrets/` and its own output in `rendered/`, so two environments in one copy would overwrite each other.

In each copy, put the settings in `env.local.sh` instead of editing `env.sh`. Git ignores this file. For example:

```bash
export PROJECT_ID=my-project
export NAME_PREFIX=team-a-posit      # unique for each environment: all cloud resource names start with it
export LICENSE_WORKBENCH=$HOME/licenses/workbench.lic
export LICENSE_CONNECT=$HOME/licenses/connect.lic
export LICENSE_PM=$HOME/licenses/package-manager.lic
```

The scripts ask you to type `delete` before `down` and `teardown`. To run them from another script or in the background, set `ASSUME_YES=1`.

## Deploying with Argo CD

The folder [argocd/](argocd/README.md) has Argo CD examples that use the same values files. Option 1 is one Application for each product: Posit's chart, plus a values file from your git repository. Option 2 is an optional wrapper chart. To try option 1 in the test cluster, use these steps in place of `deploy.sh all`:

```bash
./scripts/deploy.sh bootstrap && ./scripts/deploy.sh storage && ./scripts/deploy.sh gateway
./scripts/argocd.sh install    # Argo CD into namespace argocd
./scripts/argocd.sh apply      # Package Manager -> Connect -> Workbench, each synced and healthy
./scripts/deploy.sh pm-policy && ./scripts/deploy.sh smoke
```

The test has no git server, so `argocd.sh` puts the values inline in each Application. `./scripts/argocd.sh remove` and then `./scripts/argocd.sh wrapper` test option 2. Before you run `infra.sh down`, run `./scripts/argocd.sh uninstall`. If you do not, Argo CD creates the deleted objects again.

## Not tested yet

The docs mention these items, but we did not run them in this setup:

- Filestore Enterprise multishare through a StorageClass.
- Deployment with Flux.
- Argo CD that reads the values from a git repository or the charts from an OCI registry. (The test puts the values inline.)
- The Kustomize and plugin options for required labels in `argocd/README.md`.
- Secret Manager for Posit's secrets, as mounted files or synced Secrets.
- Metrics collection with Google-managed Prometheus.
- PodDisruptionBudgets or longer grace periods in place of `safe-to-evict`.
- More than one replica of each product.
- HTTPS at the Gateway.
- Single sign-on.

## More information

- [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md): what is different on Autopilot for storage, images, Gateway API, and GitOps, and a checklist for production.
- [docs/troubleshooting.md](docs/troubleshooting.md): errors we saw, and how to fix them.
- [suggestions.md](suggestions.md): changes we suggest to Posit's charts, images, and docs.
- Posit docs: [Helm charts](https://docs.posit.co/helm/), [Workbench on Kubernetes](https://docs.posit.co/ide/server-pro/admin/job_launcher/kubernetes_plugin.html), [Connect off-host execution](https://docs.posit.co/connect/admin/), [Package Manager on Kubernetes](https://docs.posit.co/rspm/admin/), [storage recommendations](https://docs.posit.co/getting-started/storage.html).
