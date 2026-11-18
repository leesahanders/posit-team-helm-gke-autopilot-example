# Suggestions for Posit's Helm charts, images, and docs

Improvements to Posit's charts at [rstudio/helm](https://github.com/rstudio/helm) (`rstudio-pm`, `rstudio-connect`, `rstudio-workbench`, and the shared `rstudio-library`), the session / content images, and the GKE docs. They come from deploying all three products on **GKE Autopilot** with this repo: Gateway API ingress, Filestore NFS, Cloud SQL, and a GitOps-style workflow in mind.

Tested with chart versions `rstudio-pm` 0.20.7, `rstudio-connect` 0.21.4, `rstudio-workbench` 0.22.7 (all 2026.10.0).

**None of these is a hard blocker.** Every item has a values-file workaround today, and `values/` in this repo uses them. The suggestions would make the charts safe by default and save each team from rediscovering the workarounds.

Evidence levels:
- **Seen live**: reproduced on a running Autopilot cluster.
- **From rendering**: found with `helm template`, confirmed in the rendered output.
- **From review**: read from the chart source or Posit docs; not reproduced.

## Summary

| # | Where | Suggestion | Evidence | Impact |
|---|---|---|---|---|
| 1 | rstudio-pm | Default ephemeral storage that fits a PyPI/CRAN sync, or a dedicated temp volume | Seen live | **High**: PM evicted in a loop on Autopilot |
| 2 | all three | Default (or document) resource requests for Autopilot, including **ephemeral storage for session and content pods** | Seen live | **High**: Workbench sessions evicted before opening; servers run on 500m CPU |
| 3 | images (+ chart defaults) | Default session / content images lack system libraries that Package Manager binaries need | Seen live | **High**: Shiny content fails to deploy on the default image |
| 4 | rstudio-workbench, rstudio-connect | Apply common labels to session and content pods | Seen live | **High** under a required-labels policy: every session and content run rejected |
| 5 | rstudio-workbench | Make `helm template` (Argo CD / Flux) behaviour explicit for generated keys | From rendering | **High** for GitOps: users logged out on every sync |
| 6 | all three | Autopilot guidance: protect pods from node consolidation | Seen live | **High** on Autopilot: consolidation moves the Workbench server and can kill running sessions |
| 7 | rstudio-workbench | Mount shared storage into session pods by default | Seen live | Medium: `Permission denied` in every session; features fail quietly |
| 8 | rstudio-workbench | Fix `extensions.autoUpdate: false` in the default Positron / VS Code settings (must be `"off"`) | From review | Medium: extensions auto-update despite the chart's intent |
| 9 | all three | Native Gateway API (`HTTPRoute`) support | Seen live (via `extraObjects`) | Medium: works, but everyone hand-writes it |
| 10 | rstudio-library | Skip `null` values when rendering config files | From rendering | Medium: a layered values file can't unset an inherited setting |
| 11 | all three | Google-managed Prometheus `PodMonitoring` option | From review | Medium: metrics silently not collected on GKE |
| 12 | rstudio-workbench (+ others) | Accept keys and DB config from any mounted file (CSI), not only Kubernetes Secrets | From review | Medium: blocks "mount-only" secret policies |
| 13 | rstudio-pm | Built-in ownership init container, instead of an upgrade-only hook | From review | Medium: new NFS shares not writable by uid 999 |
| 14 | rstudio-pm | Reconsider `enableSandboxing: true` as the default on Kubernetes | From review | Low/Medium: blocks Autopilot, gives no isolation on GKE nodes anyway |
| 15 | docs | GKE examples: Gateway API, a 3600 s backend timeout, Autopilot notes | From review | Medium: the current GKE example drops WebSockets every 60 s |
| 16 | distribution | Publish charts as OCI artifacts, if not already | From review | Low: eases mirroring to Artifact Registry / Harbor |

## Details

### 1. Package Manager: ephemeral storage on Autopilot (seen live)

PM's `resources` block is disabled by default. On Autopilot, a pod without requests gets 500m CPU, 2Gi memory and **1Gi ephemeral storage**, with limits forced equal to requests. On first startup PM syncs PyPI and writes a 1.3 GB+ snapshot into `Server.TempDir` (default `/tmp`, local disk). The pod exceeds 1Gi and is evicted ("Pod ephemeral local storage usage exceeds the total limit of containers 1Gi"); the replacement starts the same download; we saw 13+ evictions in about 6 minutes. Even with `resources.*.enabled: true`, the chart's default `ephemeralStorage` (request 100Mi, limit 200Mi) fails the same way. `Server.TempDir` can't be pointed at the shared volume: the docs say it may not be under `Server.DataDir`.

**Suggestions:** raise the default `ephemeralStorage` well above a sync file's size (we use 10Gi), or add a `tempStorage` value that mounts an `emptyDir` / generic ephemeral volume and sets `Server.TempDir` to it. Document it in the README. Also note Posit's own sizing minimum (2 cores / 4 GB) next to the chart's defaults.

Workaround: `resources` in [`values/package-manager.yaml`](values/package-manager.yaml).

### 2. Resource requests for Autopilot (seen live)

Workbench and Connect also ship without requests, so their servers run at Autopilot's 500m / 2Gi / 1Gi with no burst. More seriously:
- **Workbench sessions are evicted.** The launcher profile sets CPU and memory but not ephemeral storage, so session pods get 1Gi. The session-init container copies the IDE into local storage; a Positron session exceeded 1Gi before it opened (shown as *Finished*), and an RStudio session started, then was killed (exit 137). Users can't fix it from the New Session dialog.
- **Connect content pods** get the same 1Gi, and their runtime is copied into an `emptyDir` that counts against it. They also get no CPU / memory unless `Scheduler.*` is set.

**Suggestions:** default `launcher.templateValues.pod.ephemeralStorage` to a few GiB (or document it prominently); give Connect an equivalent value rather than requiring a hand-written `defaultResourceJobBase`; add a "GKE Autopilot" README section covering requests (Autopilot bills by them and forces limits = requests).

Workarounds: `launcher.templateValues.pod.ephemeralStorage` in [`values/workbench.yaml`](values/workbench.yaml); `defaultResourceJobBase` and `config.Scheduler` in [`values/connect.yaml`](values/connect.yaml).

### 3. Default images vs. Package Manager binaries (seen live)

`posit/workbench-session` and `posit/connect-content` come in three variants: no suffix, `-min`, and `-std`. The no-suffix tag (also what the Workbench chart's default computes to) has ~257 system packages and **no `libuv`**. Package Manager's Linux binary of the R package `fs` needs `libuv.so.1` at load time, so it installs and then fails: `error testing if 'fs' can be loaded … libuv.so.1: cannot open shared object file` (Connect: `r-missing-system-library`). `fs` is a dependency of `sass` → `bslib` → `shiny`, so this breaks Shiny apps. The `-std` variant (~738 packages, ~1.6 GB vs 0.7 GB compressed) has it.

**Suggestions:** include the runtime libraries that common PM binaries link against in the default variant, or make the charts default to `-std`; document what each variant is for.

Workaround: the `-std` tags in [`values/workbench.yaml`](values/workbench.yaml) and [`values/connect.yaml`](values/connect.yaml).

### 4. Labels on session and content pods (seen live)

`pod.labels` only reaches the server pod. Workbench session pods (`launcher.templateValues.pod.labels`, default `{}`) and Connect content pods (`backends.kubernetes.defaultResourceJobBase`) get none. Many platforms enforce required labels (cost center, team, app ID) with admission policy; then every session launch and content run is rejected, with errors far from the cause.

**Suggestion:** a chart-wide `commonLabels` (or `global.labels`) applied to every rendered object **and** merged into the session and content templates. Document which pods `pod.labels` covers.

Workaround: the `labels` blocks in all three values files.

### 5. `helm template` (Argo CD, Flux) and generated keys (from rendering)

Workbench generates `secure-cookie-key` (`uuidv4`) and `launcher.pem` (`genPrivateKey`) when no value or `existingSecret` is given, and uses `lookup` to reuse the existing Secret on upgrade. Under `helm template`, `lookup` returns nothing, so **new keys are generated on every render**: two offline renders gave two different cookie keys. Under Argo CD that rotates the keys on every sync, logging everyone out and breaking running sessions. With both `existingSecret`s set, the render contains no key data. Only the Workbench chart uses `lookup`.

**Suggestions:** a README section "Deploying with Argo CD / Flux / helm template" stating that `secureCookieKey.existingSecret` and `launcherPem.existingSecret` are **required**; optionally warn in NOTES (or `fail`) when `lookup` can't reach a cluster and the values would be generated.

Workaround: `existingSecret` for both keys in [`values/workbench.yaml`](values/workbench.yaml).

### 6. Node consolidation on Autopilot (seen live)

Autopilot's cluster autoscaler removed a node and moved the Workbench and Connect server pods to another one, interrupting users. Nothing in the charts protects them (no PodDisruptionBudget, no annotation), and session / content pods are exposed the same way: a moved session pod ends the user's session. A Workbench server restart also breaks session launches and project switches already in progress.

On Autopilot, `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` makes a pod an *extended duration* pod: no eviction for scale-down or node auto-upgrades for at least 7 days (not protected from preemption, maintenance, node repair or OOM; at most 50 such workloads per cluster), at no extra cost. Connect's `Kubernetes.RenderedContentAnnotation` can apply it to rendered content only, which the docs recommend over interactive content.

**Suggestion:** an "Autopilot" section in each README covering this, plus the PodDisruptionBudget option (`podDisruptionBudget` exists in all three charts) for platforms that forbid the annotation.

Workaround: the `safe-to-evict` annotations in all three values files. See [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md) for alternatives.

### 7. Shared storage in session pods (seen live)

The Workbench chart adds the home volume to `launcher-mounts` automatically, but never the shared-storage volume, which it mounts only into the server at `/var/lib/rstudio-server`. In every RStudio session: `system error 13 (Permission denied) [path: /var/lib/rstudio-server/shared-storage/sessions/rstudio]`, and features such as *New Project* failed quietly. Posit's Job Launcher docs recommend mounting the shared storage path into session containers at the same path ("Failure to do so could cause subtle, unintended issues").

**Suggestion:** when `sharedStorage.mount` is true, append a `launcher-mounts` entry for it, the way the home mount is appended.

Workaround: `config.serverDcf.launcher-mounts` in [`values/workbench.yaml`](values/workbench.yaml).

### 8. `extensions.autoUpdate` in the default settings (from review)

The chart's default `vscode-user-settings.json` and `positron-user-settings.json` set `"extensions.autoUpdate": false`. Since Code OSS 1.130 the setting is a string enum; per the Workbench 2026.09.0 upgrade notes a boolean "will silently stop applying", falling back to `"on"`.

**Suggestion:** change the chart defaults to `"off"`.

### 9. Gateway API support (seen live, via `extraObjects`)

All three charts default `ingress.enabled: false`, which is right for Gateway API users. But `HTTPRoute`, `GCPBackendPolicy` and `HealthCheckPolicy` have to be hand-written in `extraObjects`, with the Service name hard-coded from the release name. Getting the Service name or health-check path wrong gives silent 502s.

**Suggestion:** an `httpRoute` values block that renders an `HTTPRoute` for the chart's own Service (`parentRefs`, `hostnames`, `filters`), and optionally GKE `GCPBackendPolicy` / `HealthCheckPolicy` with the right path per product: `/health-check` for Workbench (which also needs `server-health-check-enabled=1`), `/__ping__` for Connect, `/__cluster-health__` for PM.

Workaround: `extraObjects` in all three values files.

### 10. `null` renders as `key=<nil>` (from rendering)

Helm only drops a `null` for keys the chart has a default for. In free-form config maps like `config.server."rserver.conf"`, the `null` survives and the `rstudio-library` ini helper writes the literal `key=<nil>`. For Connect's gcfg, a `null` section renders an empty section (harmless).

**Suggestion:** skip `nil` values in `rstudio-library`'s config rendering, so a layered values file (base + environment overlay, a common GitOps pattern) can remove a setting.

### 11. Google-managed Prometheus (from review)

The charts offer `serviceMonitor` (Prometheus Operator) and `prometheus.io/*` annotations. GKE Autopilot runs Google-managed Prometheus, which uses its own `PodMonitoring` resource and ignores the annotations, so metrics aren't collected.

**Suggestion:** a `podMonitoring.enabled` option rendering `PodMonitoring` for the metrics port (Workbench 8989, Connect 3232, PM 2112).

### 12. Secrets from mounted files (from review)

Platforms using the Secrets Store CSI driver may prefer mounting secrets over syncing them into Kubernetes Secrets. Licenses can already be mount-only (disable `license.file.secret`, add a volume, set `*_LICENSE_FILE_PATH`), but that's undocumented. Workbench's `secureCookieKey`, `launcherPem` and `config.database.conf` are mounted as Secret volumes, so they need native Secrets. (GKE's managed Secret Manager add-on only mounts; Secret Manager's separate sync feature creates native Secrets.) Workbench's `WORKBENCH_POSTGRES_PASSWORD_FILE` already lets the DB password come from a file.

**Suggestion:** for each secret input, also accept "already mounted at path X", and document the mount-only license pattern.

### 13. PM ownership on new NFS shares (from review)

PM runs as uid 999 and NFS ignores `fsGroup`, so a fresh share owned by root isn't writable. The chart's fix is a `post-upgrade` chown Job, which doesn't run on first install (and becomes a PostSync hook under Argo CD).

**Suggestion:** an opt-in built-in init container that chowns the data directory before PM starts, as root without privileges (allowed on Autopilot).

Workaround: `initContainers` in [`values/package-manager.yaml`](values/package-manager.yaml).

### 14. `enableSandboxing: true` default (from review)

With sandboxing on (the default), PM's pod gets `seccompProfile: Unconfined`, which Autopilot doesn't allow. On GKE nodes PM also logs "User namespaces are not supported on this system so Git builds will be run without process isolation/sandboxing", so the setting blocks Autopilot without giving isolation there.

**Suggestion:** document that it only matters for Git builds and must be `false` on Autopilot; consider defaulting to `false`.

### 15. GKE docs (from review)

The GKE examples use the classic `gce` Ingress with `BackendConfig` `timeoutSec: 60`. On Google load balancers the backend timeout caps the **lifetime of a WebSocket**, so Shiny apps and Workbench sessions drop every 60 seconds. There's also no GKE reference architecture (AWS and Azure only).

**Suggestions:** Gateway API examples (external `gke-l7-global-external-managed` and internal `gke-l7-rilb`) with `timeoutSec: 3600`, session affinity and the right health checks; raise the classic example's timeout; a GKE Autopilot page covering items 1, 2, 3, 6 and 14.

### 16. Chart distribution as OCI (from review)

Charts come from the classic repo `https://helm.rstudio.com`. If Posit doesn't already publish OCI artifacts, doing so (and documenting `helm pull` / `helm push oci://…`) would simplify mirroring into Artifact Registry or Harbor.
