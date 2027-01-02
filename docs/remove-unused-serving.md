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

Install Helm and have `kubectl`, `jq`, Python 3 and PyYAML available. Select and
verify the intended cluster context, then keep using it explicitly below:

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
kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -A -o json |
  jq -r '.items[] | [.metadata.namespace, .metadata.name,
    .metadata.annotations["meta.helm.sh/release-name"]] | @tsv'
```

Only proceed if every row is in `kserve` and owned by `kserve-runtime-configs`.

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

It inspects all three retired Helm release manifests and their delete hooks,
compares their CRDs with the retained KServe release manifests, and checks live
Helm ownership. **Stop if it reports an error, a shared CRD, an unexpected owner
or a delete hook.** The check cannot discover every external CRD consumer;
review integrations and the workload lists above separately.

## 2. Uninstall in order

Uninstall the old controller first. This also removes the Inference Extension
and llm-d CRDs owned by that release:

```bash
helm --kube-context "$CTX" uninstall kserve-llmisvc -n kserve --wait --timeout 10m
```

Remove **only** the old controller's finalizer from the release-owned presets;
other finalizers are preserved. Run this in Bash with `jq`:

```bash
(
  set -euo pipefail
  kubectl --context "$CTX" get llminferenceserviceconfigs.serving.kserve.io -n kserve -o json |
    jq -c '.items[] | select(.metadata.annotations["meta.helm.sh/release-name"] == "kserve-runtime-configs")' |
    while IFS= read -r item; do
      name=$(jq -r '.metadata.name' <<<"$item")
      finalizers=$(jq -c '[.metadata.finalizers[]? | select(. != "serving.kserve.io/llmisvcconfig-finalizer")]' <<<"$item")
      patch=$(jq -nc --argjson finalizers "$finalizers" '{metadata:{finalizers:$finalizers}}')
      kubectl --context "$CTX" patch llminferenceserviceconfigs.serving.kserve.io "$name" \
        -n kserve --type merge -p "$patch"
    done
)
```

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
