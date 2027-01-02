# Remove the retired serving components

This one-time procedure is **only for an existing cluster** that has the old
`kserve-llmisvc`, `kserve-runtime-configs` and `kserve-llmisvc-crd` Helm
releases. A new cluster does not need it. It removes the unused
LLMInferenceService controller, its presets and CRDs; it does not remove the
KServe InferenceService controller or the `coder` model.

**Before merging, publishing to a tracked branch, or pointing Argo CD at this
version:** migrate any workload using the `model` ServiceAccount or `model-s3`
Secret away from them, and verify the replacement works. Argo CD may prune the
ServiceAccount as soon as it syncs this change, independently of OpenTofu.
If migration cannot be verified first, pause automated sync and pruning and do
not manually sync this version until it is complete.

**Before either `tofu apply` or `tofu destroy` from this version**, complete the
ordered uninstall below. The removed destroy-time provisioner no longer strips
the presets' finalizers; either command can otherwise hang during cleanup. The
controller's webhook also rejects deleting presets while it runs, so order
matters. The uninstall commands change the live cluster. Review them, verify the
target, and back up your OpenTofu state before running them.

## 1. Check the target and dependencies

Install Helm and have OpenTofu, `kubectl`, `jq`, Python 3 and PyYAML available.
Initialize `tofu/` if needed. Select the intended cluster context and keep it
unchanged throughout the procedure:

```bash
CTX=$(kubectl config current-context)
printf 'Target context: %s\n' "$CTX"
kubectl --context "$CTX" get nodes
helm --kube-context "$CTX" list -n kserve
```

Stop if this is not the intended cluster or the releases are missing. Confirm
that no workloads or integrations use the resources the old charts own:

```bash
for resource in \
  llminferenceservices.serving.kserve.io \
  inferencepools.inference.networking.k8s.io \
  inferencepools.inference.networking.x-k8s.io \
  inferencemodelrewrites.llm-d.ai \
  inferenceobjectives.llm-d.ai; do
  kubectl --context "$CTX" get "$resource" -A
done
kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -A
```

All five workload lists must be empty. The config list should contain only the
`kserve-runtime-configs` release's presets in namespace `kserve`. **Stop** if
there are custom configs, workloads, missing CRDs, or any other consumers of
these CRDs: deleting a CRD deletes its custom resources. Verify ownership:

```bash
(
  set -euo pipefail
  configs=$(kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -A -o json)
  jq -r '.items[] | [.metadata.namespace, .metadata.name,
    .metadata.annotations["meta.helm.sh/release-name"],
    .metadata.annotations["meta.helm.sh/release-namespace"]] | @tsv' <<<"$configs"
  jq -e 'all(.items[]; .metadata.namespace == "kserve" and
    .metadata.annotations["meta.helm.sh/release-name"] == "kserve-runtime-configs" and
    .metadata.annotations["meta.helm.sh/release-namespace"] == "kserve")' <<<"$configs" >/dev/null
)
```

Stop if the command fails: each config must be in `kserve` and owned by release
`kserve-runtime-configs` **in namespace `kserve`**.

Before allowing Argo CD to sync this version, inspect the desired manifests and
live workloads for dependencies on the `model` ServiceAccount or `model-s3`
Secret. For the default model, these commands help verify the InferenceService
and its pods after migration:

```bash
kubectl --context "$CTX" -n vllm get inferenceservices -o json |
  jq -r '.items[] | [.metadata.name, (.spec.predictor.serviceAccountName // "default"),
    (.spec.predictor.model.storageUri // "-")] | @tsv'
kubectl --context "$CTX" -n vllm get pods -o json |
  jq -r '.items[] | [.metadata.name, (.spec.serviceAccountName // "default")] | @tsv'
```

Check other workloads and Secret references too; these listings are not a
complete dependency scan. If anything still depends on the account or Secret,
migrate it and verify replacement pods before enabling sync. For a destroy-only
path, do not sync this GitOps change while workloads still depend on them.

Before **any** uninstall, run the read-only CRD preflight from the repository
root:

```bash
scripts/check-serving-crds.sh "$CTX"
```

It first compares the selected context's API server with the cluster recorded
in OpenTofu state and stops on a mismatch. It then inspects all three retired
Helm release manifests and their delete hooks, compares CRDs with the retained
KServe manifests, and checks live Helm ownership. In particular,
`clusterstoragecontainers.serving.kserve.io` must be owned by `kserve-crd` in
namespace `kserve`. **Stop if the preflight reports any error.** If the context
or state changes, recheck before uninstalling. The check cannot discover every
external CRD consumer; review integrations and the workload lists separately.

## 2. Uninstall in order

Uninstall the old controller first. This also removes the Inference Extension
and llm-d CRDs owned by that release:

```bash
helm --kube-context "$CTX" uninstall kserve-llmisvc -n kserve --wait --timeout 10m
```

Remove **only** the old controller's finalizer from the release-owned presets;
other finalizers are preserved. Run this in Bash with `jq`:

```bash
# Strip finalizers from verified Helm-owned presets only.
(
  set -euo pipefail
  configs=$(kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -A -o json)
  jq -e 'all(.items[]; .metadata.namespace == "kserve" and
    .metadata.annotations["meta.helm.sh/release-name"] == "kserve-runtime-configs" and
    .metadata.annotations["meta.helm.sh/release-namespace"] == "kserve")' <<<"$configs" >/dev/null
  jq -c '.items[] | select((.metadata.finalizers // []) |
    index("serving.kserve.io/llmisvcconfig-finalizer") != null)' <<<"$configs" |
    while IFS= read -r item; do
      name=$(jq -er '.metadata.name' <<<"$item")
      version=$(jq -er '.metadata.resourceVersion' <<<"$item")
      finalizers=$(jq -c '[.metadata.finalizers[] | select(. != "serving.kserve.io/llmisvcconfig-finalizer")]' <<<"$item")
      patch=$(jq -nc --arg version "$version" --argjson finalizers "$finalizers" '
        [{op:"test",path:"/metadata/resourceVersion",value:$version},
         {op:"replace",path:"/metadata/finalizers",value:$finalizers}]')
      kubectl --context "$CTX" patch llminferenceserviceconfigs.serving.kserve.io "$name" \
        -n kserve --type json -p "$patch"
    done
)
```

The patch checks each config's resource version and fails if it changes after
inspection. If any command fails, stop and recheck ownership before retrying.
Verify the finalizer is gone and resolve any other finalizers before proceeding:

```bash
kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -n kserve -o json |
  jq -r '.items[] | [.metadata.name, (.metadata.finalizers // [] | join(","))] | @tsv'
```

Then remove the presets, confirm there are no remaining configs, and remove the
separate LLMInferenceService CRD release:

```bash
helm --kube-context "$CTX" uninstall kserve-runtime-configs -n kserve --wait --timeout 10m
kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -A
```

Stop if the list is not empty. Only after verifying that it is empty, remove the
old CRD release:

```bash
helm --kube-context "$CTX" uninstall kserve-llmisvc-crd -n kserve --wait --timeout 10m
```

If a command fails, investigate before moving to the next step; do not remove
the separate `kserve-crd` release. In the version
inspected for this migration it owns the shared KServe serving CRDs, including
`clusterstoragecontainers.serving.kserve.io`.

## 3. Reconcile or destroy with OpenTofu

After the releases have been removed, remove the obsolete `model_s3_access_key`
and `model_s3_secret_key` entries from your ignored `tofu/tofu.auto.tfvars`.
From `tofu/`, run `tofu init`, then choose **one** of these paths:

- **Keep the cluster:** inspect `tofu plan`, then run `tofu apply` only if the
  plan is expected. It should remove the old cleanup resource and `model-s3`
  Secret. An in-place update of `helm_release.applications` removes Argo CD's
  redundant namespace-creation option; it must not delete the Application. The
  cluster, model namespace and KServe controller must not be replaced or
  destroyed. The plan may also contain previously pending changes, such as a
  runtime upgrade. Check `scripts/status.sh` from the repository root afterwards.
- **Destroy the cluster:** inspect `tofu plan -destroy`, then run `tofu destroy`
  only if the intended cluster and resources are listed. No preceding `tofu
  apply` is required. Destroy removes the cluster and default monitoring
  volumes; retained volumes can continue billing.

Argo CD prunes the unused `model` ServiceAccount when it syncs this version of
`gitops/vllm`, so complete the migration above first. The external bucket and
its keys are not managed or deleted by these procedures; review their billing
and revoke unused keys separately. Old state backups may still contain the former
S3 credentials, so continue to protect them.
