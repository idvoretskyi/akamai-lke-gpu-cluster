# Remove the retired serving components

This one-time procedure is **only for an existing cluster** that has the old
`kserve-llmisvc`, `kserve-runtime-configs` and `kserve-llmisvc-crd` Helm
releases. A new cluster does not need it. It removes the unused
LLMInferenceService controller, its presets and CRDs; it does not remove the
KServe InferenceService controller or the `coder` model.

**Do this before applying this version of OpenTofu.** The old finalizer cleanup
was a destroy-time provisioner, which does not run once its resource block is
removed. Applying first can leave preset deletion stuck. The controller's
webhook also rejects deleting the presets while it is running, so order matters.
These commands change the live cluster; review them and verify the target before
running them. Back up your OpenTofu state and confirm you can restore it.

## 1. Check the target and dependencies

Install Helm and have `kubectl` and `jq` available. Select and verify the
intended cluster context, then keep using it explicitly in the commands below:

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
The model must not use the `model` ServiceAccount or `model-s3` Secret. If you
changed the model to use S3, migrate it back to Hugging Face before continuing.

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

## 3. Reconcile OpenTofu and GitOps

After the releases have been removed, remove the obsolete `model_s3_access_key`
and `model_s3_secret_key` entries from your ignored `tofu/tofu.auto.tfvars`.
From `tofu/`, run `tofu init`, inspect `tofu plan`, and only then run
`tofu apply`. The plan may also include unrelated changes already pending in
your checkout, such as a runtime upgrade. It should remove the old cleanup
resource and `model-s3` Secret. An in-place update of `helm_release.applications`
removes Argo CD's redundant namespace-creation option; it must not delete the
Application. The cluster, model namespace and KServe controller must not be
replaced or destroyed. Stop if anything unexpected is planned.

Argo CD prunes the unused `model` ServiceAccount when it syncs this version of
`gitops/vllm`. Check `scripts/status.sh` from the repository root afterwards.
The external bucket and its keys are not managed or deleted by this procedure;
review their billing and revoke unused keys separately. Old state backups may
still contain the former S3 credentials, so continue to protect them.
