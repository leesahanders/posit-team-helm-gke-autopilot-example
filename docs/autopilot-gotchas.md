# Posit Team on GKE Autopilot: gotchas and why each setting exists

What we ran into deploying Workbench, Connect and Package Manager (2026.10.0) on GKE Autopilot, and what in `values/` handles it. The short version: **it works, with no privileged mode and no Autopilot rejections**, as long as you set resources explicitly, protect pods from node consolidation, and pick the right images and storage.

## Autopilot

**Every pod without requests gets 500m CPU / 2Gi memory / 1Gi ephemeral storage, and limits are forced equal to requests** (no bursting). 1Gi of local disk is the trap:

| Pod | What happened at 1Gi | Setting |
|---|---|---|
| Package Manager | First PyPI sync writes 1.3 GB+ to `/tmp`; pod evicted in a loop | `resources` (10Gi ephemeral, 2 CPU / 8Gi) in `package-manager.yaml` |
| Workbench session | Session-init copies the IDE into local storage; Positron exceeded 1Gi before opening, RStudio was killed after starting (exit 137) | `launcher.templateValues.pod.ephemeralStorage` in `workbench.yaml` |
| Connect content | Runtime copied into an `emptyDir` that counts against the limit | `defaultResourceJobBase` container `ephemeral-storage` in `connect.yaml` |

Eviction messages say `Pod ephemeral local storage usage exceeds the total limit of containers 1Gi`. Connect content also needs `config.Scheduler` CPU/memory, or it runs on the 500m / 2Gi default. The Workbench and Connect *servers* still use the default here; size them for your user count in production.

**Nothing privileged is needed.** All three servers, a root-but-unprivileged NFS setup job, session pods and content pods were admitted unchanged, in a project where Autopilot privileged allowlists are blocked by org policy. The one Autopilot incompatibility is Package Manager's `enableSandboxing: true` (seccomp `Unconfined`), so it's off.

**Node consolidation moves pods.** Autopilot's autoscaler removed a node and moved the Workbench and Connect servers mid-test. A moved Workbench server breaks session launches and project switches in progress; a moved session pod ends that user's session. The values set `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` on the three servers and on session pods, and Connect's `RenderedContentAnnotation` on rendered content only (not Shiny apps, which would stop the cluster scaling down whenever an app is open). On Autopilot this protects a pod from scale-down and node auto-upgrades for at least 7 days, at no extra cost (Autopilot bills per pod, not per node). It doesn't protect against preemption, maintenance, node repair or OOM, and a cluster can have at most 50 such workloads (distinct CPU requests).

### If your platform forbids `safe-to-evict: "false"`

| Alternative | What it does | Limits |
|---|---|---|
| Longer `pod.terminationGracePeriodSeconds` | The pod gets time to shut down cleanly before it's killed | The pod still goes away: users are still bounced and sessions still end. The autoscaler may cap how much grace it honours on scale-down. The Workbench chart has no grace-period setting for **session** pods. |
| `podDisruptionBudget` (all three charts) | Standard Kubernetes; the autoscaler won't evict below `minAvailable` | With 1 replica it blocks eviction much like the annotation. With 2+ replicas it allows one at a time (needs a license with enough activations). |
| Protect rendered content only | Connect `RenderedContentAnnotation`; leave interactive content and sessions unprotected | Sessions and Shiny users still get interrupted |
| Workbench auto-suspend for idle sessions | Less running state to lose | Doesn't help active sessions |

(These alternatives weren't tested here.)

## Images

Use the **`-std`** variants of `posit/workbench-session` and `posit/connect-content`. The no-suffix variant lacks system libraries that Package Manager's Linux binaries load at runtime: the R package `fs` (needed by `sass` → `bslib` → `shiny`) fails with `libuv.so.1: cannot open shared object file`, and Connect reports `r-missing-system-library`. If you build your own images, include the same system libraries. In the content image, R is at `/opt/R/4.6.1/bin/R`, Python at `/opt/python/3.15.1/bin/python3`, Quarto at `/opt/quarto/bin/quarto`. Without a `quarto` block in `executionEnvironments`, Connect refuses Quarto content ("No environment satisfies the required language versions").

## Storage (Filestore)

- Posit's storage guidance: Filestore **Basic** is the primary recommendation on GCP; Zonal and Enterprise have higher latency (replicated). Google Cloud Storage isn't supported for any of the products (FUSE mounts lack locking, real file ownership and the < 1 ms latency Posit asks for), and Package Manager supports only local, NFS or S3.
- **Basic through a StorageClass creates a whole instance per PVC** (Basic SSD minimum 2.5 TiB each). Hence one instance with static PersistentVolumes per product (`k8s/storage.yaml.tpl`).
- Multishare (many volumes on one instance) exists only on Enterprise. If you use it, add `mountOptions: [lookupcache=pos]` to the StorageClass (Posit's HA recommendation), and delete the PVCs before deleting the cluster, or the instance is orphaned and keeps billing. (Not tested in this repo.)
- Package Manager runs as uid 999 and NFS ignores `fsGroup`: the `initContainers` entry makes its share writable.
- The chart doesn't mount Workbench's **shared storage** into session pods; without the `launcher-mounts` entry every session logs `Permission denied` on `/var/lib/rstudio-server/shared-storage` and *New Project* fails quietly.
- Posit recommends at least 500 GB for Package Manager in production (Bioconductor alone can be 220 GB per release).

## Ingress (Gateway API)

- All three charts default `ingress.enabled: false`. Gateway API objects go in `extraObjects`: one `HTTPRoute` per product, attached to a shared Gateway in another namespace (`k8s/gateway.yaml.tpl` only accepts routes from the Posit namespace).
- **Backend timeout 3600 s** (`GCPBackendPolicy`). On Google load balancers it's the maximum life of a WebSocket, not an idle timeout: older GKE examples use 60 s, which drops Shiny apps and sessions every minute.
- **Health checks** (`HealthCheckPolicy`): Workbench `/health-check` (needs `server-health-check-enabled=1`, otherwise the LB probes `/`, gets a 302 and returns 502s), Connect `/__ping__`, Package Manager `/__cluster-health__`.
- On the internal LB (`gke-l7-rilb`), a **new route can take ~10 minutes** to reach every proxy: until then you get `404` with body `fault filter abort` (and some requests succeed while others fail), even though the route is `Accepted` and the backend `HEALTHY`.
- The extensions gallery for Positron / VS Code from Package Manager requires HTTPS with a trusted certificate (or a private CA via `NODE_EXTRA_CA_CERTS`); it's not set up here.

## Secrets and GitOps

- Workbench's `secure-cookie-key` and `launcher.pem` must come from `existingSecret`. Under `helm template` (Argo CD, Flux) the chart would otherwise generate new ones on every render and log everyone out.
- GKE's managed Secret Manager add-on only **mounts** secrets as files. Workbench's keys and `database.conf` are mounted from Kubernetes Secrets, so they need a native Secret: Secret Manager's separate **sync** feature (`--enable-secret-sync`, GKE 1.33+, enabled on the cluster by `scripts/infra.sh`) can create them. Licenses can be mount-only (`license.file.secret: false` + a volume + `*_LICENSE_FILE_PATH`). Not tested here.
- Package Manager blocklist rules (vulnerability blocking) live in its database, not its config, so they're created with `rspm` (`./scripts/deploy.sh pm-policy`); with GitOps, run it from a Job with an API token.
- Strict vulnerability blocking (`--vulns`) blocks *any* known vulnerability, including low severity: content that pins old versions fails to build with `403 Forbidden` from Package Manager (we hit it with a gallery example pinning `tornado` 6.5.10). `PM_VULN_RULE=--min-severity=7.0` blocks only high and critical.
- Changes to Connect's `executionEnvironments` don't restart Connect: by design, the mounted file updates and Connect reloads it within ~1–2 minutes.

## Labels and permissions

- `pod.labels` only reaches the server pods. Session pods (`launcher.templateValues.pod.labels`) and content pods (`defaultResourceJobBase…metadata.labels`) need their own, or a required-labels policy rejects them.
- Workbench and Connect create a Role and RoleBinding so they can launch pods. If your deployment tool can't create RBAC, have it pre-created and set `rbac.create: false`.
- The charts create no CRDs and nothing cluster-scoped. The `extraObjects` use GKE-provided resources (Gateway API, `GCPBackendPolicy`, `HealthCheckPolicy`).

## Production checklist

- **TLS at the Gateway:** a certificate on the listener; Workbench `auth-cookies-force-secure: 1`, `www-same-site: lax`, `www-enable-origin-check: 1`; Connect `HTTP.ForceSecure: true`; Package Manager `HTTP.ForceSecure: true`, `HTTP.NoWarning: true`; `https://` in every `Server.Address`.
- **SSO:** SAML / OIDC instead of the local test user and password auth (commented blocks in `values/`). Then consider rootless Workbench (`pod.runAsRoot: false`).
- **Database:** a dedicated (or HA) Cloud SQL tier, one user per product, `sslmode=verify-full` with `sslrootcert`; size connection pools (`MaxOpenConnections`) against `max_connections`.
- **Upgrades:** don't run two versions at once (Connect: "do not run different versions of Connect in one environment"; Package Manager: take all nodes offline first). Use `strategy.type: Recreate` (or scale to 1) for version upgrades, and back up the database and data directories.
- **Workbench HA:** check your license's activations before running 2 replicas; add a `podDisruptionBudget`.
- **Sizing:** Workbench and Connect server `resources`; Package Manager storage ≥ 500 GB; session profiles in `launcher.kubernetes.profiles.conf`.
- **Network:** private nodes + Cloud NAT if your platform requires it; allow egress to `rspm-sync.rstudio.com`, Posit license activation, and `open-vsx.org` (or your mirror).
- **Identity:** dedicated Workload Identity service accounts for Workbench sessions (`launcher.templateValues.pod.serviceAccountName`) and Connect content (already set up); never bind GCP IAM to the namespace's `default` service account.
