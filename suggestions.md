# Suggestions for Posit's Helm charts, images, and docs

This page lists changes that we suggest for Posit's Helm charts at [rstudio/helm](https://github.com/rstudio/helm), for the session and content images, and for the GKE docs. The charts are `rstudio-pm`, `rstudio-connect`, `rstudio-workbench`, and the shared `rstudio-library`.

We found these items when we deployed all three products on GKE Autopilot with this repository. The setup uses Gateway API for ingress, Filestore for NFS storage, and Cloud SQL. We tested chart versions `rstudio-pm` 0.20.7, `rstudio-connect` 0.21.4, and `rstudio-workbench` 0.22.7 (all 2026.10.0).

Most items have a workaround in the values files today, and the files in `values/` use these workarounds. One item has no workaround in the values files: labels on the Deployment and the Service (item 4). On a cluster that requires labels on those objects, it blocks the install. The suggested changes make the charts safe by default, so that each team does not have to find the workarounds again.

Each item has one of these evidence levels:

- Seen live: we saw the problem on a running Autopilot cluster.
- From rendering: we found it with `helm template` and saw it in the output.
- From review: we read it in the chart source or the Posit docs, but did not reproduce it.

## Summary

| # | Where | Suggestion | Evidence | Impact |
|---|---|---|---|---|
| 1 | rstudio-pm | Give Package Manager enough ephemeral storage for a sync | Seen live | High. Autopilot stops Package Manager again and again. |
| 2 | All three | Set or document resource requests for Autopilot, including ephemeral storage for session and content pods | Seen live | High. Workbench sessions stop before they open. |
| 3 | Images | Add the system libraries that Package Manager binaries need to the default images | Seen live | High. Shiny content fails on the default image. |
| 4 | All three | Add one value (`commonLabels`) that labels every object the chart creates | Seen live | Blocker if a policy requires labels on Deployments or Services. No values-file workaround. |
| 5 | rstudio-workbench | Document how `helm template` (Argo CD, Flux) handles the generated keys | From rendering | High for GitOps. Users are logged out on every sync. |
| 6 | All three | Tell Autopilot users how to protect pods from node consolidation | Seen live | High on Autopilot. Running sessions can stop. |
| 7 | rstudio-workbench | Mount shared storage into session pods by default | Seen live | Medium. Every session logs `Permission denied`. |
| 8 | rstudio-workbench | Change `extensions.autoUpdate: false` to `"off"` in the default settings | From review | Medium. Extensions update when they must not. |
| 9 | All three | Support Gateway API (`HTTPRoute`) in the charts. Work is in progress in [rstudio/helm#865](https://github.com/rstudio/helm/pull/865). | Seen live | Medium. Every team writes the routes by hand. |
| 10 | rstudio-library | Skip `null` values when the chart writes configuration files | From rendering | Medium. You cannot remove a setting in a second values file. |
| 11 | All three | Add an option for Google-managed Prometheus (`PodMonitoring`) | From review | Medium. GKE does not collect the metrics. |
| 12 | rstudio-workbench | Accept keys and database configuration from mounted files | From review | Medium. Some secret policies block the chart. |
| 13 | rstudio-pm | Make the shared storage writable at first install | From review | Medium. A new NFS share is not writable for Package Manager. |
| 14 | rstudio-pm | Turn `enableSandboxing` off by default, or document it | From review | Low to medium. It blocks Autopilot. |
| 15 | Docs | Update the GKE examples | From review | Medium. The current example drops WebSockets every 60 seconds. |
| 16 | Distribution | Publish the charts as OCI artifacts | From review | Low. It makes copies in private registries easier. |

## Details

### 1. Package Manager needs more ephemeral storage on Autopilot

Ephemeral storage is the local disk space that a pod can use. Autopilot gives a pod 500m CPU, 2Gi memory, and 1Gi ephemeral storage if the pod does not request more. It also sets each limit equal to the request. The `resources` block in the Package Manager chart is off by default, so Package Manager gets these defaults.

At first start, Package Manager syncs PyPI. It writes a file of more than 1.3 GB to `Server.TempDir`, which is `/tmp` on the local disk. The pod goes over 1Gi, and Autopilot evicts (stops and removes) it with this message: "Pod ephemeral local storage usage exceeds the total limit of containers 1Gi". The new pod starts the same download. We saw more than 13 evictions in about 6 minutes.

If you turn on `resources.*.enabled: true`, the chart default for `ephemeralStorage` (request 100Mi, limit 200Mi) fails in the same way. You cannot move `Server.TempDir` to the shared volume, because the docs do not allow it under `Server.DataDir`.

We suggest a larger default for `ephemeralStorage` (we use 10Gi). Another option is a `tempStorage` value that mounts an `emptyDir` volume and sets `Server.TempDir` to it. Please also show the Posit minimum size (2 cores, 4 GB) next to the chart defaults.

Workaround: `resources` in [`values/package-manager.yaml`](values/package-manager.yaml).

### 2. Resource requests for Autopilot

The Workbench and Connect charts also have no resource requests by default. Their servers get the Autopilot defaults from item 1, and they cannot use more CPU when they need it. The pods that Workbench and Connect start at run time have larger problems:

- Workbench session pods get 1Gi of ephemeral storage. The launcher profile sets CPU and memory only. A session-init container copies the IDE into local storage. A Positron session went over 1Gi before it opened, and Workbench showed it as Finished. An RStudio session started, and then Autopilot stopped it (exit code 137). Users cannot change ephemeral storage in the New Session dialog.
- Connect content pods also get 1Gi. Connect copies its runtime into an `emptyDir` volume, which uses the same space. The pods get no CPU or memory requests unless `Scheduler.*` is set.

We suggest a default of a few GiB for `launcher.templateValues.pod.ephemeralStorage`, or a clear note in the README. We also suggest a simple Connect value for this, so that users do not have to write a `defaultResourceJobBase` by hand. A "GKE Autopilot" section in the README can explain that Autopilot bills by requests and sets limits equal to requests.

Workarounds: `launcher.templateValues.pod.ephemeralStorage` in [`values/workbench.yaml`](values/workbench.yaml), and `defaultResourceJobBase` and `config.Scheduler` in [`values/connect.yaml`](values/connect.yaml).

### 3. The default images do not have all libraries that Package Manager binaries need

The images `posit/workbench-session` and `posit/connect-content` come in three variants: no suffix, `-min`, and `-std`. The Workbench chart uses the no-suffix variant by default. That variant has about 257 system packages and does not have `libuv`.

Package Manager serves a Linux binary of the R package `fs`. This binary needs `libuv.so.1` when R loads it. The package installs, and then it fails with `error testing if 'fs' can be loaded … libuv.so.1: cannot open shared object file`. Connect shows the error `r-missing-system-library`. Shiny needs `fs` (through `sass` and `bslib`), so Shiny apps fail. The `-std` variant has `libuv`. It has about 738 packages and is about 1.6 GB compressed, compared with 0.7 GB.

We suggest one of two changes. Add the libraries that common Package Manager binaries need to the default variant, or use `-std` as the default in the charts. Please also document what each variant is for.

Workaround: the `-std` tags in [`values/workbench.yaml`](values/workbench.yaml) and [`values/connect.yaml`](values/connect.yaml).

### 4. Labels on every object (`commonLabels`)

Many platforms require labels such as cost center, team, or app ID. An admission policy (a rule that the cluster checks before it creates an object) rejects objects without them. The released charts give you labels in only some places:

- `pod.labels` labels the server pod only.
- Workbench session Jobs, Pods, and Services: `launcher.templateValues.{job,pod,service}.labels`. They are empty by default.
- Connect content Jobs, Pods, and Services: the `metadata` in `backends.kubernetes.defaultResourceJobBase` and `defaultResourceServiceBase`.
- The Deployment, the Service, and the other objects that the chart creates: no value. The Deployment has no `metadata.labels` at all.

We tested this with a policy that requires four labels. With `pod.labels` set, the policy rejects the Deployment and the Service of all three charts. So the install cannot finish, and nothing in the values files can fix it. Workbench and Connect keep the runtime labels above: session and content Jobs and Pods were admitted, and so were the content Services.

We suggest one chart-wide value, `commonLabels`, as the Chronicle chart already has. The chart adds it to `metadata.labels` on every object, and to the pod template. Requirements:

- Never add it to the selector labels. A Deployment's selector cannot change, so this would break `helm upgrade` for existing installs.
- Keep the default empty, so that nobody else's output changes.
- Include the Role and RoleBinding. In Workbench these come from `rstudio-library.rbac`, which labels only the ServiceAccount.
- Say whether `extraObjects` get the labels. (Users write those objects in full, so they can add labels themselves.)
- Decide whether `commonLabels` also flows to session and content pods. This is friendlier, but a larger change.

We tested a draft of this change on the same cluster, with the policy active: `helm upgrade` succeeded for all three charts, and the Deployments and Services had the labels. The only object without labels was the Workbench Role and RoleBinding, as described above.

Please also document which objects `pod.labels` covers.

Workaround today: the `labels` blocks in all three values files cover the pods and runtime objects. For Deployments and Services, the options are outside the chart. See "Required labels" in [argocd/README.md](argocd/README.md).

### 5. `helm template` (Argo CD, Flux) and the generated keys

If you do not give Workbench a `secure-cookie-key` and a `launcher.pem`, the chart generates them. On an upgrade, it uses the Helm `lookup` function to read the existing keys from the cluster. Argo CD and Flux run `helm template`, which cannot read the cluster, so `lookup` returns nothing. The chart then makes new keys on every render. We rendered the chart twice offline and got two different cookie keys.

With Argo CD, this means new keys on every sync. All users are logged out, and running sessions stop working. If you set `existingSecret` for both keys, the output has no key data. Only the Workbench chart uses `lookup`.

We suggest a README section about Argo CD, Flux, and `helm template`. It must say that `secureCookieKey.existingSecret` and `launcherPem.existingSecret` are required. The chart can also show a warning, or stop, when `lookup` cannot read the cluster and no `existingSecret` is set.

Workaround: `existingSecret` for both keys in [`values/workbench.yaml`](values/workbench.yaml).

### 6. Node consolidation on Autopilot

Node consolidation is when Autopilot moves pods off a node so that it can remove the node. During our test, Autopilot removed a node and moved the Workbench and Connect server pods. Users lost their connection. The charts do not protect these pods, because they set no PodDisruptionBudget and no annotation. A PodDisruptionBudget is a rule that limits how many pods of a workload can stop at the same time.

Session and content pods have the same problem. When Autopilot moves a session pod, the user's session ends. When the Workbench server restarts, session starts and project changes that are in progress fail.

On Autopilot, the annotation `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` protects a pod from consolidation and from node upgrades for at least 7 days. It costs nothing extra. It does not protect against preemption, maintenance, node repair, or out-of-memory events, and a cluster can have at most 50 such workloads. In Connect, `Kubernetes.RenderedContentAnnotation` puts the annotation on rendered content only. The docs recommend this over protecting interactive content.

We suggest an "Autopilot" section in each README that explains this. It can also describe the `podDisruptionBudget` value, which all three charts have, for platforms that do not allow the annotation.

Workaround: the `safe-to-evict` annotations in all three values files. For other options, see [docs/autopilot-gotchas.md](docs/autopilot-gotchas.md).

### 7. Shared storage in session pods

The Workbench chart adds the home volume to `launcher-mounts`, so session pods get it. The chart does not do this for the shared storage volume, which it mounts into the server only, at `/var/lib/rstudio-server`. Every RStudio session logged `system error 13 (Permission denied) [path: /var/lib/rstudio-server/shared-storage/sessions/rstudio]`. Features such as New Project failed without a clear error.

The Posit Job Launcher docs say to mount the shared storage path into session containers at the same path. They also say: "Failure to do so could cause subtle, unintended issues."

We suggest that the chart adds a `launcher-mounts` entry for shared storage when `sharedStorage.mount` is true, in the same way that it adds the home volume.

Workaround: `config.serverDcf.launcher-mounts` in [`values/workbench.yaml`](values/workbench.yaml).

### 8. `extensions.autoUpdate` in the default settings

The chart's default `vscode-user-settings.json` and `positron-user-settings.json` set `"extensions.autoUpdate": false`. Since Code OSS 1.130, this setting takes a string, not a true or false value. The Workbench 2026.09.0 upgrade notes say that a true or false value "will silently stop applying", and that the setting then falls back to `"on"`.

We suggest that you change the chart defaults to `"off"`.

### 9. Gateway API support

All three charts set `ingress.enabled: false` by default, which suits Gateway API users. But you must write the `HTTPRoute`, `GCPBackendPolicy`, and `HealthCheckPolicy` objects yourself in `extraObjects`. You must also type the Service name, which depends on the release name. If the Service name or the health check path is wrong, the load balancer returns 502 errors without a clear cause.

We suggest a values block that creates an `HTTPRoute` for the chart's own Service, with `parentRefs`, `hostnames`, and `filters`. As an option, the chart can also create the GKE `GCPBackendPolicy` and `HealthCheckPolicy`, with the correct health check path for each product:

- Workbench: `/health-check`. Workbench also needs `server-health-check-enabled=1`.
- Connect: `/__ping__`.
- Package Manager: `/__cluster-health__`.

Pull request [rstudio/helm#865](https://github.com/rstudio/helm/pull/865) ("Gateway api resources", open on 2026-11-18) adds this. It adds a `gatewayApi` block (`enabled`, `parentRefs`, `hosts`, `annotations`, `labels`) that is off by default. It also adds `templates/httproute.yaml` to all three charts, with examples for AWS and kgateway. After a release, this block replaces the `HTTPRoute` that we wrote by hand. For example, for Workbench:

```yaml
gatewayApi:
  enabled: true
  parentRefs:
    - name: shared-gateway
      namespace: gateway-infra
  hosts:
    - host: workbench.posit.internal
      paths: ["/"]
```

The pull request creates `HTTPRoute` objects only. On GKE, you still need `GCPBackendPolicy` (a 3600-second timeout and session affinity) and `HealthCheckPolicy` (the health check path) in `extraObjects`. Without them, the default backend timeout ends WebSockets early. Also, the load balancer checks `/` on Workbench, gets a redirect (302), and marks Workbench as unhealthy. We suggest that the pull request, or a later one, adds the GKE policies as an option. At a minimum, it can add a GKE example next to the AWS and kgateway examples.

Workaround: `extraObjects` in all three values files. No released chart has `gatewayApi` yet.

### 10. `null` becomes `key=<nil>`

In a values file, `null` usually removes a setting. Helm removes it only when the chart has a default for that key. In free-form configuration such as `config.server."rserver.conf"`, the `null` stays. The `rstudio-library` helper then writes the text `key=<nil>` into the file. For the Connect configuration file, a `null` section becomes an empty section, which does no harm.

We suggest that `rstudio-library` skips `nil` values when it writes configuration files. Then a second values file (for example, one for each environment, which is common with GitOps) can remove a setting.

### 11. Google-managed Prometheus

The charts support `serviceMonitor` (for the Prometheus Operator) and `prometheus.io/*` annotations. GKE Autopilot uses Google-managed Prometheus instead. It reads its own `PodMonitoring` objects and ignores the annotations, so it collects no metrics from the products.

We suggest a `podMonitoring.enabled` option that creates a `PodMonitoring` object for the metrics port: Workbench 8989, Connect 3232, Package Manager 2112.

### 12. Secrets from mounted files

Some platforms use the Secrets Store CSI driver to mount secrets as files. They do not want to copy the secrets into Kubernetes Secrets. You can already mount the license files this way, but the docs do not explain how: turn off `license.file.secret`, add a volume, and set `*_LICENSE_FILE_PATH`.

Workbench mounts `secureCookieKey`, `launcherPem`, and `config.database.conf` from Kubernetes Secrets, so these must be real Secrets. GKE's Secret Manager add-on only mounts files. A separate Secret Manager feature can copy secrets into Kubernetes Secrets. Workbench already supports `WORKBENCH_POSTGRES_PASSWORD_FILE` for the database password.

We suggest that each secret value also accepts a path to a file that is already mounted. Please also document how to mount the license files.

### 13. Package Manager and new NFS shares

Package Manager runs as user ID 999. NFS ignores the Kubernetes `fsGroup` setting, so Package Manager cannot write to a new share that root owns. The chart fixes ownership with a `post-upgrade` Job. This Job does not run at first install. With Argo CD, it runs as a PostSync hook.

We suggest an optional init container (a container that runs before the main one) that changes the owner of the data folder before Package Manager starts. It runs as root, but without extra privileges, which Autopilot allows.

Workaround: `initContainers` in [`values/package-manager.yaml`](values/package-manager.yaml).

### 14. `enableSandboxing: true` by default

Sandboxing is on by default. It gives the Package Manager pod `seccompProfile: Unconfined`, which Autopilot does not allow. Sandboxing only affects builds from Git sources. On GKE nodes, Package Manager also logs "User namespaces are not supported on this system so Git builds will be run without process isolation/sandboxing". So on GKE the setting blocks Autopilot and gives no isolation.

We suggest a note that `enableSandboxing` must be `false` on Autopilot. Please also think about `false` as the default.

### 15. GKE docs

The GKE examples use the older `gce` Ingress with `BackendConfig` `timeoutSec: 60`. On Google load balancers, this timeout is the longest time that a WebSocket can stay open. Shiny apps and Workbench sessions lose their connection every 60 seconds. Posit also has no GKE reference architecture, only AWS and Azure.

We suggest:

- Gateway API examples for an external load balancer (`gke-l7-global-external-managed`) and an internal one (`gke-l7-rilb`), with `timeoutSec: 3600`, session affinity, and the correct health checks.
- A longer timeout in the current Ingress example.
- A GKE Autopilot page that covers items 1, 2, 3, 6, and 14.

### 16. Charts as OCI artifacts

You get the charts from the repository `https://helm.rstudio.com`. Many teams copy charts into a private registry such as Artifact Registry or Harbor. OCI artifacts make this easier. If Posit does not publish them yet, we suggest that it does. Please also document `helm pull` and `helm push oci://…`.

## Related issues and pull requests in rstudio/helm

We searched the issues and pull requests in [rstudio/helm](https://github.com/rstudio/helm) on 2026-11-18. This section links the ones that match the items above, and open bugs that you can run into with a setup like this one. Check the links for the current state.

### Items above that already have issues or pull requests

| Item | Related | State on 2026-11-18 | Notes |
|---|---|---|---|
| 2. Resources on Autopilot | [#698](https://github.com/rstudio/helm/pull/698), [#701](https://github.com/rstudio/helm/pull/701) | Merged | These added `launcher.templateValues.pod.ephemeralStorage`, the value that we use. Its default is still empty. |
| 2. Resources on Autopilot | [#306](https://github.com/rstudio/helm/issues/306) "Connect: allow specifying resources in templates" | Open | A policy on AKS rejected content pods without resources, which is the same problem in another cloud. A maintainer points to `Scheduler.*`, which is what we use. |
| 2 and 4. Content pod settings | [#752](https://github.com/rstudio/helm/issues/752) | Open | The Helm docs recommend `job-json-overrides` for Connect jobs. Connect ignores it when templates are on, which is the default. Use `defaultResourceJobBase`. |
| 4. Labels on every object | [#804](https://github.com/rstudio/helm/issues/804), [#805](https://github.com/rstudio/helm/issues/805) "Support for adding annotations to deployment spec" (Package Manager, Workbench) | Open on 2026-12-01 | The same gap for annotations: the Deployment's own metadata cannot be set. A `commonLabels` change could add `deployment.labels` and `deployment.annotations` too. |
| 4. Labels on content pods | [#720](https://github.com/rstudio/helm/issues/720) "What is the correct way to modify the pod spec for Connect" | Open | The same confusion about which value reaches which pod. |
| 6. Node consolidation | [#716](https://github.com/rstudio/helm/issues/716) "document content pod anti-affinity recommendations" | Open | Spreads content pods, so that memory pressure on one node evicts fewer of them. |
| 6. Node consolidation | [#378](https://github.com/rstudio/helm/pull/378), [#412](https://github.com/rstudio/helm/pull/412) | Merged | These added `podDisruptionBudget` and `terminationGracePeriodSeconds`, the alternatives to `safe-to-evict`. |
| 7. Shared storage in session pods | [#162](https://github.com/rstudio/helm/issues/162) "Make `launcher-mounts` append instead of replace" | Open since 2022 | A maintainer says that the team operator can fix it. In chart 0.22.7, our list of mounts did keep the chart's home mount. |
| 8. Default settings files | [#813](https://github.com/rstudio/helm/issues/813), [#390](https://github.com/rstudio/helm/issues/390) | Closed, open | Earlier problems with the default `positron-user-settings.json` (invalid JSON) and `rstudio-prefs.json`. We found no issue about `extensions.autoUpdate`. |
| 9. Gateway API | [#865](https://github.com/rstudio/helm/pull/865) | Open | See item 9. |
| 9. Gateway API | [#52](https://github.com/rstudio/helm/issues/52) "Create ingress examples" | Open since 2021 | Ingress examples in general. |
| 9. Health checks | [#959](https://github.com/rstudio/helm/pull/959) | Merged | The Package Manager readiness probe now uses `/__cluster-health__`. Our `HealthCheckPolicy` uses the same path. |
| 10. `null` values and configuration files | [#960](https://github.com/rstudio/helm/pull/960), [#961](https://github.com/rstudio/helm/pull/961) | Open | These change how `rstudio-library` writes ini files and lists. Check whether they also skip `null`. |
| 10. Configuration files | [#93](https://github.com/rstudio/helm/issues/93) "allow unsetting `RPackageRepository` defaults" | Closed | An earlier case of "I cannot remove a default". |
| 12. Secrets | [#736](https://github.com/rstudio/helm/pull/736), [#760](https://github.com/rstudio/helm/pull/760), [#535](https://github.com/rstudio/helm/pull/535) | Merged, merged, closed | More Workbench values can come from existing Secrets. None of these accept a mounted file. |
| 13. Ownership on NFS | [#148](https://github.com/rstudio/helm/issues/148) "EFS shared storage and chown" | Open | On NFS that blocks root, a `chown` at startup fails. Filestore allows root by default, so we did not see it. |
| 13. Ownership on NFS | [#558](https://github.com/rstudio/helm/pull/558), [#563](https://github.com/rstudio/helm/pull/563) | Merged | These set `fsGroup: 999` for Package Manager. NFS ignores `fsGroup`, so you still need the init container. |

We found no issue or pull request for items 1, 3, 5, 11, 14, 15, and 16.

### Open bugs that you can run into

We did not hit these, but they apply to a setup like this one:

- [#908](https://github.com/rstudio/helm/issues/908): `launcher.templateValues.pod.defaultSecurityContext` writes nested fields, such as `seccompProfile`, as invalid YAML, and Kubernetes rejects the session Job. This matters if your platform requires the restricted Pod Security Standard.
- [#907](https://github.com/rstudio/helm/issues/907): `launcher.templateValues.pod.securityContext` does not reach session pods unless the session has supplemental group IDs. Hardening settings can go missing without an error.
- [#942](https://github.com/rstudio/helm/issues/942): with more than one Kubernetes Launcher cluster, the extra clusters ignore `launcher.templateValues`. Our session settings (ephemeral storage, labels, `safe-to-evict`) then do not reach their pods.
- [#944](https://github.com/rstudio/helm/issues/944): the chart sorts the sections of files such as `profiles` and `launcher.kubernetes.profiles.conf` by name, and in these files the order matters. If you add group or user sections (for example, for enforced settings or session sizes), the wrong section can win. Pull request [#961](https://github.com/rstudio/helm/pull/961) fixes this.
- [#948](https://github.com/rstudio/helm/issues/948): the chart writes all `config.session` files as ini files, also the ones that use another format, such as `r-versions`.
- [#861](https://github.com/rstudio/helm/issues/861): `suppressStdinAnnotation` has no effect.
- [#308](https://github.com/rstudio/helm/issues/308) (closed): a policy that requires a read-only root file system rejected Connect content pods on AKS. A similar policy on your platform can reject content or session pods.
