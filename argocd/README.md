# Deploying with Argo CD

This folder shows two ways to deploy the three products with Argo CD. Both use the same product settings as `../values/`.

Start with `applications/`. It keeps Posit's charts and values files as they are, which makes upgrades and support simpler. Use `wrapper/` only if your platform expects one chart for each application.

| | `applications/` (recommended) | `wrapper/` (optional) |
|---|---|---|
| What it is | One Argo CD Application for each product. Each one uses Posit's chart directly, with a values file from your git repository. | One chart of your own, with the three Posit charts as dependencies. One Argo CD Application installs it. |
| Extra objects (HTTPRoutes, GKE policies, a service account) | In each values file, under `extraObjects` | Templates in the wrapper, made from one short list (`routes:`) |
| Closeness to Posit's docs and support | The values match Posit's examples. | Each product's values sit one level down, under the chart name. |
| Upgrades | Change `targetRevision` in each Application. | Change the versions in `Chart.yaml`. |

A wrapper chart cannot add labels to the objects that the Posit charts create, for example the Deployment's own labels. Helm does not allow a chart to change another chart's objects. If your cluster requires labels on those objects, see "Required labels" below.

## Before Argo CD syncs

Argo CD only installs the charts. Create these first, as with the script-based setup:

1. The infrastructure: `./scripts/infra.sh up`, or your own cluster, database, Filestore, and Gateway.
2. The namespace, Secrets, and storage: `./scripts/deploy.sh bootstrap`, `./scripts/deploy.sh storage`, and `./scripts/deploy.sh gateway`. In your own setup, these can come from your secret tooling and your platform team.
3. A copy of `../values/` (or `wrapper/values.yaml`) in your git repository, with each `${...}` placeholder replaced by your value. Argo CD does not fill in placeholders.

## Option 1: one Application for each product (`applications/`)

1. Copy `applications/` into your git repository, and replace the `<...>` values: your git repository URL, and the chart registry if you copy Posit's charts into your own.
2. Apply `applications/root.yaml`. This app-of-apps creates the three Applications and syncs them in order: Package Manager, then Connect, then Workbench. (You can also apply the three files directly, but then Argo CD does not apply the sync waves.)
3. After the sync, run `./scripts/deploy.sh pm-policy` once to create the Package Manager vulnerability rule. Argo CD cannot create it, because the rule lives in Package Manager's database. With GitOps only, run the same `rspm` command from a Job with an API token.

Keep each `releaseName` as it is. The Service, volume, and claim names in the values files come from it.

## Option 2: the wrapper chart (`wrapper/`)

1. Copy `wrapper/` into your git repository, and fill in the `${...}` placeholders in `wrapper/values.yaml`.
2. Apply `wrapper/application.yaml`, after you replace the `<...>` git URL. Argo CD downloads the Posit charts listed in `Chart.yaml`.
3. Run `./scripts/deploy.sh pm-policy` once, as in option 1.

Use option 1 or option 2, not both. The two options create objects with the same names.

To change from option 1 to option 2 (or back), delete the first deployment completely before you install the other. Kubernetes does not let a Deployment's selector change, and the selector contains the release name.

When you delete the first deployment, the storage claims (PersistentVolumeClaims) stay. The Posit charts mark them `helm.sh/resource-policy: keep`, and both Helm and Argo CD obey this, so your data is safe. The new deployment then fails with "invalid ownership metadata", because it does not own those claims. To keep the data, give the claims to the new release before you install it. For the wrapper (release `posit-team`), run this for each claim:

```bash
kubectl -n posit annotate pvc <claim> --overwrite meta.helm.sh/release-name=posit-team \
  meta.helm.sh/release-namespace=posit argocd.argoproj.io/tracking-id-
kubectl -n posit label pvc <claim> --overwrite app.kubernetes.io/managed-by=Helm
```

`./scripts/argocd.sh wrapper` does this for you.

`wrapper/values.yaml` is a copy of `../values/` in a different shape. If you change one, change the other.

## Copying Posit's charts into your own registry

Many teams copy the charts into a private registry, for example Artifact Registry:

```bash
helm pull rstudio/rstudio-pm --version 0.20.7
helm push rstudio-pm-0.20.7.tgz oci://us-docker.pkg.dev/<project>/<repository>
```

Then, in each Application, set `repoURL: us-docker.pkg.dev/<project>/<repository>` (without `oci://`; Argo CD needs the registry to be added as a Helm OCI repository). For the wrapper, set `repository: oci://us-docker.pkg.dev/<project>/<repository>` in `Chart.yaml`.

## Required labels

Many clusters reject objects without required labels, for example cost center or team. Before you change anything, find out which object the policy checks:

- Some policies check pods only. Kyverno applies pod policies to Deployments by checking the pod template. The values files already label the server pods, and the Jobs, Pods, and Services that Workbench and Connect create at runtime. We tested that the products keep these labels.
- If the policy checks the Deployment's or the Service's own labels, the released Posit charts cannot set them. We tested this: such a policy rejects the Deployment and the Service of all three charts. These options work without a chart change:
  - The platform team adds a rule that copies the labels from the namespace onto every object in it, for example a Kyverno mutate policy or Gatekeeper `AssignMetadata`.
  - Argo CD builds the chart with Kustomize and adds the labels (`helmCharts` with `labels`). This needs `--enable-helm` in the Argo CD Kustomize build options.
  - An Argo CD Config Management Plugin runs `helm template` and then adds the labels.

## Testing this folder

`../scripts/argocd.sh` installs Argo CD in the test cluster and deploys option 1 with it. It has no git server, so it puts the rendered values inline in each Application (`helm.valuesObject`) in place of the git source. The chart, the values, and the sync are the same. See the comments at the top of the script for the order of the steps.
