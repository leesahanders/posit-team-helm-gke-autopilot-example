# Posit Team on GKE Autopilot: problems and the settings that fix them

This page lists the problems that we found when we ran Workbench, Connect, and Package Manager (2026.10.0) on GKE Autopilot. For each problem, it names the setting in `values/` that fixes it.

In short, the products work on Autopilot. No pod needs privileged mode, and Autopilot rejected no pod. You must set resources yourself, protect pods from node consolidation, and choose the correct images and storage.

## Autopilot

### Default resources

If a pod requests no resources, Autopilot gives it 500m CPU, 2Gi memory, and 1Gi ephemeral storage. Ephemeral storage is the local disk space that a pod can use. Autopilot also sets each limit equal to the request, so a pod cannot use more when it needs more.

The 1Gi of disk space causes most of the problems:

| Pod | What happened with 1Gi | Fix |
|---|---|---|
| Package Manager | The first PyPI sync writes more than 1.3 GB to `/tmp`. Autopilot stopped the pod again and again. | `resources` (10Gi ephemeral storage, 2 CPU, 8Gi memory) in `package-manager.yaml` |
| Workbench session | The session-init container copies the IDE to local disk. A Positron session went over 1Gi before it opened. An RStudio session started and then stopped (exit code 137). | `launcher.templateValues.pod.ephemeralStorage` in `workbench.yaml` |
| Connect content | Connect copies its runtime into an `emptyDir` volume, which uses the same 1Gi. | The `ephemeral-storage` setting of the container in `defaultResourceJobBase` in `connect.yaml` |

When this happens, the event says `Pod ephemeral local storage usage exceeds the total limit of containers 1Gi`.

Connect content also needs CPU and memory in `config.Scheduler`. Without it, content gets the 500m CPU and 2Gi memory default. In this repository, the Workbench and Connect servers still use the default. For production, size them for your number of users.

### Privileged mode

No pod needs privileged mode. Autopilot accepted all three servers, the session pods, the content pods, and a setup job that runs as root without privileges. We tested this in a project where an organization policy blocks privileged exceptions on Autopilot.

The only setting that Autopilot does not accept is `enableSandboxing: true` in Package Manager, because it uses seccomp `Unconfined`. The values turn it off. It only affects builds from Git sources.

### Node consolidation

Node consolidation is when Autopilot moves pods off a node so that it can remove the node. During our test, Autopilot moved the Workbench and Connect servers. When the Workbench server moves, session starts and project changes that are in progress fail. When a session pod moves, the user's session ends.

The values put the annotation `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` on the three servers and on the session pods. Connect puts it on rendered content (reports and scheduled jobs) only, through `RenderedContentAnnotation`. It does not go on interactive content such as Shiny apps. If it did, the cluster could not remove a node while a user had an app open.

On Autopilot, this annotation protects a pod from consolidation and from node upgrades for at least 7 days. It costs nothing extra, because Autopilot bills for pods, not for nodes. It does not protect against preemption, maintenance, node repair, or out-of-memory events. A cluster can have at most 50 workloads with this protection.

### If your platform does not allow `safe-to-evict: "false"`

We did not test these options:

| Option | What it does | Limits |
|---|---|---|
| A longer `pod.terminationGracePeriodSeconds` | The pod gets more time to shut down before Kubernetes stops it. | The pod still goes away. Users still lose their connection, and sessions still end. The autoscaler can ignore a long grace period. The Workbench chart has no grace period setting for session pods. |
| `podDisruptionBudget` (in all three charts) | A standard Kubernetes rule. The autoscaler does not stop more pods than the rule allows. | With 1 replica, it blocks the move in the same way as the annotation. With 2 or more replicas, one pod at a time can move. More replicas need a license with enough activations. |
| Protect rendered content only | Use Connect `RenderedContentAnnotation`. Do not protect interactive content or sessions. | Users of sessions and Shiny apps still lose their connection. |
| Suspend idle Workbench sessions | Idle sessions save their state and stop. | It does not help sessions that are in use. |

## Images

Use the `-std` variants of `posit/workbench-session` and `posit/connect-content`. The variant without a suffix does not have some system libraries that Package Manager binaries load. For example, the R package `fs` needs `libuv`. It fails with `libuv.so.1: cannot open shared object file`, and Connect shows `r-missing-system-library`. Shiny needs `fs` (through `sass` and `bslib`), so Shiny apps fail.

If you build your own images, include the same system libraries.

The first session on a new node takes 3 to 4 minutes to open. This is not a fault. Most of the time is spent downloading the images: `workbench-session-init` (about 2 GB, 1 to 2 minutes), then the session image (about 1.7 GB, 1 to 2 minutes). The downloads run one after the other. The next session on the same node opens much faster, because the node keeps the images. Autopilot adds and removes nodes, so some users wait again. To make first starts faster:

- Copy both images into Artifact Registry in the same region. Downloads are faster, and GKE image streaming starts the container before the download is complete. Image streaming does not work for images from Docker Hub or from a proxy such as Harbor.
- Keep a node ready, with low-priority placeholder pods that Autopilot removes when a session needs the space. This costs money while the node is idle.

In the content image, R is at `/opt/R/4.6.1/bin/R`, Python is at `/opt/python/3.15.1/bin/python3`, and Quarto is at `/opt/quarto/bin/quarto`. If `executionEnvironments` has no `quarto` block, Connect does not accept Quarto content. It shows "No environment satisfies the required language versions".

## Storage (Filestore)

- Posit recommends Filestore Basic on GCP. The Zonal and Enterprise tiers are slower, because they copy data to more than one place.
- Google Cloud Storage does not work for any of the three products. A mounted bucket has no file locking, no real file owners, and too much delay. Posit asks for less than 1 ms. Package Manager supports local disk, NFS, and S3 only.
- If you use Filestore Basic through a StorageClass, Filestore creates one instance for each volume. A Basic SSD instance is at least 2.5 TiB. For this reason, this repository uses one instance and one static PersistentVolume for each product (`k8s/storage.yaml.tpl`).
- Only the Enterprise tier can put many volumes on one instance (multishare). If you use it, add `mountOptions: [lookupcache=pos]` to the StorageClass, as Posit recommends. Delete the PVCs before you delete the cluster. If you do not, the Filestore instance stays and you continue to pay for it. We did not test multishare.
- Package Manager runs as user ID 999, and NFS ignores the Kubernetes `fsGroup` setting. The `initContainers` entry makes the share writable for Package Manager.
- The Workbench chart does not mount shared storage into session pods. Without the `launcher-mounts` entry, every session logs `Permission denied` on `/var/lib/rstudio-server/shared-storage`, and New Project does not work.
- For production, Posit recommends at least 500 GB for Package Manager. Bioconductor alone can use 220 GB for each release.

## Ingress (Gateway API)

- The three charts set `ingress.enabled: false` by default. The Gateway API objects go in `extraObjects`. Each product gets one `HTTPRoute`. Each route connects to a shared Gateway in another namespace. The Gateway in `k8s/gateway.yaml.tpl` accepts routes from the Posit namespace only.
- The backend timeout is 3600 seconds, in `GCPBackendPolicy`. On Google load balancers, this timeout is the longest time that a WebSocket can stay open, not an idle timeout. Older GKE examples use 60 seconds, so Shiny apps and sessions lose their connection every minute.
- Each product needs its own health check path, in `HealthCheckPolicy`. Workbench uses `/health-check`, which needs `server-health-check-enabled=1`. Without it, the load balancer checks `/`, gets a redirect (302), and returns 502 errors. Connect uses `/__ping__`. Package Manager uses `/__cluster-health__`.
- On the internal load balancer (`gke-l7-rilb`), a new route can take about 10 minutes to reach every proxy. Until then, some requests get `404` with the text `fault filter abort`, and others work. This happens even when the route shows `Accepted` and the backend shows `HEALTHY`.
- Package Manager can serve VS Code extensions to Positron and VS Code. This needs HTTPS with a trusted certificate, or a private certificate authority through `NODE_EXTRA_CA_CERTS`. This repository does not set it up.

## Secrets and GitOps

- Workbench's `secure-cookie-key` and `launcher.pem` must come from `existingSecret`. Argo CD and Flux use `helm template`. Without `existingSecret`, the chart makes new keys on every render, and all users are logged out.
- The GKE Secret Manager add-on can only mount secrets as files. Workbench reads its keys and `database.conf` from Kubernetes Secrets, so it needs real Secrets. A separate Secret Manager feature can copy secrets into Kubernetes Secrets (`--enable-secret-sync`, GKE 1.33 and later). `scripts/infra.sh` turns it on for the cluster. You can mount the license files instead of using a Secret: set `license.file.secret: false`, add a volume, and set `*_LICENSE_FILE_PATH`. We did not test these options.
- Package Manager keeps its blocklist rules (for vulnerability blocking) in its database, not in its configuration. You create them with `rspm`, through `./scripts/deploy.sh pm-policy`. With GitOps, run the same command from a Job with an API token.
- The default rule (`--min-severity=7.0`) blocks only high and critical vulnerabilities. The strict rule (`--vulns`) blocks every known vulnerability, also low ones. With the strict rule, content that asks for an old version fails with `403 Forbidden` from Package Manager. We saw this with a gallery example that asks for `tornado` 6.5.10, and with the Connect extensions "Chat with Content" and "Content Health Monitor", which ask for `opentelemetry-api` 1.45.1. The Connect UI then shows only "An error occurred while building the content".
- Connect does not restart when you change `executionEnvironments`. This is by design. The mounted file updates, and Connect reads it again after 1 to 2 minutes.

## Labels and permissions

Many clusters have a policy (for example Kyverno or Gatekeeper) that rejects objects without labels such as cost center or team. Which labels you can set depends on the object:

| Object | Setting | Tested |
|---|---|---|
| Server pods | `pod.labels` | Yes |
| Workbench session Job, Pod, and Service | `launcher.templateValues.job.labels`, `.pod.labels`, and `.service.labels` | Yes. Workbench keeps all three. The Service is named `service-<id>`, not after the session. |
| Connect content Job, its Pod, and its Service | `metadata.labels` and `spec.template.metadata.labels` in `defaultResourceJobBase`, and `metadata.labels` in `defaultResourceServiceBase` | Yes. Connect keeps all three. |
| The Deployment and Service of each product, and the other objects that the chart creates | None in the released charts (`rstudio-pm` 0.20.7, `rstudio-connect` 0.21.4, `rstudio-workbench` 0.22.7) | Yes: a policy that requires labels rejects the Deployment and the Service of all three charts, even when `pod.labels` is set. |

The values files set all the labels that the released charts allow. If your policy checks Deployments or Services, see "Required labels" in [../argocd/README.md](../argocd/README.md) for the options.

To find out which objects your policy checks, ask for the full rejection message: it names the kind of object.
- Workbench and Connect create a Role and a RoleBinding, so that they can start pods. If your deployment tool cannot create these, ask your platform team to create them, and set `rbac.create: false`.
- The charts create no CRDs and no objects outside the namespace. The objects in `extraObjects` use resource types that GKE provides: Gateway API, `GCPBackendPolicy`, and `HealthCheckPolicy`.

## Checklist for production

- HTTPS at the Gateway: add a certificate to the listener, and use `https://` in each `Server.Address`. Also set:
  - Workbench: `auth-cookies-force-secure: 1`, `www-same-site: lax`, and `www-enable-origin-check: 1`.
  - Connect: `HTTP.ForceSecure: true`.
  - Package Manager: `HTTP.ForceSecure: true` and `HTTP.NoWarning: true`.
- Single sign-on: use SAML or OIDC in place of the local test user and the Connect password login. The values files have SAML settings in comments. After that, think about running Workbench without root (`pod.runAsRoot: false`).
- Database: use a dedicated or high-availability Cloud SQL tier, and one database user for each product. Use `sslmode=verify-full` with `sslrootcert`. Make sure that the connection pools (`MaxOpenConnections`) fit in `max_connections`.
- Upgrades: do not run two versions of a product at the same time. The Connect docs say "do not run different versions of Connect in one environment". For Package Manager, stop all nodes first. For a version upgrade, use `strategy.type: Recreate`, or scale to one replica. Back up the database and the data folders first.
- Workbench with more than one replica: make sure that your license has enough activations, and add a `podDisruptionBudget`.
- Sizes: set `resources` for the Workbench and Connect servers. Give Package Manager at least 500 GB of storage. Set the session sizes in `launcher.kubernetes.profiles.conf`.
- Network: if your platform requires it, use private nodes and Cloud NAT. Allow outbound connections to `rspm-sync.rstudio.com`, to Posit license activation, and to `open-vsx.org` (or your copy of it).
- Identity: use a separate Workload Identity service account for Workbench sessions (`launcher.templateValues.pod.serviceAccountName`) and for Connect content (already set up). Do not give Google Cloud permissions to the `default` service account of the namespace.
