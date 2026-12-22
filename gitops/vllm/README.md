# gitops/vllm

The model workload, synced by the Argo CD Application `vllm` that OpenTofu
bootstraps (`helm_release.applications` in `tofu/platform.tf`). Argo CD deploys
it into the `vllm` namespace with automated prune and self-heal, so `kubectl
edit` changes are reverted: change things here and push.

| File | What |
|---|---|
| `inferenceservice.yaml` | KServe `InferenceService` `qwen4-35b-a3b` (Standard mode) using the `kserve-llamacpp-cuda` runtime on the GPU pool |
| `serviceaccount.yaml` | ServiceAccount `model`, referencing the S3 credentials Secret |
| `podmonitor.yaml` | Prometheus `PodMonitor` scraping llama-server metrics |
| `kustomization.yaml` | Kustomize entry point Argo CD renders |

## The InferenceService

- `runtime: kserve-llamacpp-cuda`, `modelFormat: gguf`: the runtime (chart
  `tofu/charts/kserve-runtimes`) holds the image and default `llama-server` args.
- `-hf unsloth/Qwen4-35B-A3B-GGUF:UD-Q3_K_XL`: llama-server downloads the GGUF
  into `LLAMA_CACHE` (set by the runtime, on the 50 Gi Block Storage volume
  `model-cache`, so it survives pod restarts and GPU node replacement).
- No `-ngl`, `-ot` or `--n-cpu-moe`: the runtime's `--fit` decides at startup how much
  of the model fits the 20 GB card, and any of those flags turns it off.
- Memory 4Gi/12Gi: the n-gram table is mmap'd and lives in the page cache.
- OpenTofu creates the `model-cache` volume; without it the pod does not start.
- Probes on `/health` :8080, with a 4 hour startup budget for the download.
- `deploymentMode: Standard`, `Recreate` strategy, one replica: one GPU.
- The API is served at `/v1/...` with Host `qwen4-35b-a3b-vllm.kserve.local`.
- `nodeSelector` + toleration: lands on the tainted GPU pool.

## Swapping the model

Change the `-hf` argument, commit, push. The 50 Gi volume fits one ~32 GB model
and old files stay on it, so delete the old model first:

```bash
scripts/model-cache.sh                          # what is there, and the free space
scripts/model-cache.sh rm models--org--name     # the name as listed
```

Don't delete a model that is being downloaded. A running model keeps working
until its pod restarts, and the space is freed only then. If you switched first and the new download ran out of space, run the same
commands: they also work while the model pod is failing.

Or keep both: raise `model_cache_size` in `tofu/locals.tf` and run `tofu apply`
(a volume can grow, not shrink). For a vLLM model, add an
`LLMInferenceService` instead (the `kserve-llmisvc-*` charts are still installed).

## Gated models

Llama, Gemma and similar need a Hugging Face token. The weights are fetched by
KServe's storage initializer (an init container), so the token goes to that
container through a `ClusterStorageContainer`, as in the
[KServe docs](https://kserve.github.io/website/docs/getting-started/genai-first-isvc).
Create the secret once, outside Git:

```bash
kubectl create secret generic hf-secret -n vllm --from-literal=HF_TOKEN=hf_xxx
```

and add a `ClusterStorageContainer` for `hf://` URIs to this directory (and to
`kustomization.yaml`):

```yaml
apiVersion: serving.kserve.io/v1alpha1
kind: ClusterStorageContainer
metadata:
  name: hf-hub
spec:
  container:
    name: storage-initializer
    image: kserve/storage-initializer:v0.21.0
    env:
      - name: HF_TOKEN
        valueFrom:
          secretKeyRef:
            name: hf-secret   # resolved in the LLMInferenceService's namespace
            key: HF_TOKEN
    # Same limits as tofu/values/kserve.yaml: the 1Gi default is OOM-killed
    # downloading multi-GB checkpoints. Keep the image tag in step with
    # chart_versions.kserve in tofu/locals.tf.
    resources:
      requests: {cpu: 100m, memory: 512Mi}
      limits: {cpu: "1", memory: 4Gi}
  supportedUriFormats:
    - prefix: hf://
```

For a token managed in Git, use an encrypted-secrets tool such as Sealed
Secrets or External Secrets instead of a plain Secret.
