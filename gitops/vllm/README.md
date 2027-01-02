# gitops/vllm

The model workload, synced by the Argo CD Application `vllm` that OpenTofu
bootstraps (`helm_release.applications` in `tofu/platform.tf`). Argo CD deploys
it into the `vllm` namespace with automated prune and self-heal, so `kubectl
edit` changes are reverted: change things here and push.

| File | What |
|---|---|
| `inferenceservice.yaml` | KServe `InferenceService` `coder` (Standard mode) using the `kserve-llamacpp-cuda` runtime on the GPU pool |
| `serviceaccount.yaml` | ServiceAccount `model`, referencing the S3 credentials Secret |
| `podmonitor.yaml` | Prometheus `PodMonitor` scraping llama-server metrics |
| `kustomization.yaml` | Kustomize entry point Argo CD renders |

## The InferenceService

- `runtime: kserve-llamacpp-cuda`, `modelFormat: gguf`: the runtime (chart
  `tofu/charts/kserve-runtimes`) holds the image and default `llama-server` args.
- `-hf unsloth/Muse-Glimmer-1.5-30B-GGUF:UD-Q4_K_XL`: llama-server downloads the
  GGUF, and the drafter that `--spec-type` asks for, into `LLAMA_CACHE` (the `hostPath` `/var/lib/model-cache` on the GPU node, so it
  survives pod restarts but not node replacement).
- No `-ngl`, `-ot` or `--n-cpu-moe`: the runtime's `--fit` decides at startup how much
  of the model fits the 20 GB card, and any of those flags turns it off.
- Memory 4Gi/12Gi: saved prompts live here, and with Qwen4 also the experts and
  n-gram table that don't go on the GPU.
- Probes on `/health` :8080, with a 4 hour startup budget for the download.
- `deploymentMode: Standard`, `Recreate` strategy, one replica: one GPU.
- The API is served at `/v1/...` with Host `coder-vllm.kserve.local`.
- `nodeSelector` + toleration: lands on the tainted GPU pool.

## Swapping the model

Edit `args` in `inferenceservice.yaml`, commit, push. Keep the name and alias
`coder`, so scripts and clients don't change. Old files stay in the node's cache:
switching back is quick, but check the free disk space if you switch often.

For Qwen4-35B-A3B, the faster alternative ([performance notes](../../docs/operations.md#performance)), replace
all of `args` with:

```yaml
      args:
        - -hf
        - unsloth/Qwen4-35B-A3B-GGUF:UD-Q3_K_XL
        - --alias
        - coder
        - --no-mmproj-offload # images on the CPU, vRAM for the model
        - --cache-ram
        - "2048"
        - --threads
        - "3"
```

For a vLLM model, add an
`LLMInferenceService` instead (the `kserve-llmisvc-*` charts are still installed).

## Gated models

Some repositories require you to accept their terms and supply a Hugging Face
read token. The current `-hf` argument makes **llama-server** download the
weights, so the token must be available to its container, not just KServe's
storage initializer. Create a Secret outside Git (this prompts without echo):

```bash
read -rs -p 'Hugging Face token: ' HF_TOKEN; echo
printf '%s' "$HF_TOKEN" | kubectl create secret generic hf-secret -n vllm --from-file=HF_TOKEN=/dev/stdin
unset HF_TOKEN
```

Add the following entry to `spec.predictor.model.env` in
`inferenceservice.yaml` alongside `HF_HOME`:

```yaml
        - name: HF_TOKEN
          valueFrom:
            secretKeyRef:
              name: hf-secret
              key: HF_TOKEN
```

Commit the reference, not the token. Use an encrypted-secrets tool such as
Sealed Secrets or External Secrets if you need to manage the Secret in Git.
