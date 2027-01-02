# AGENTS.md

This is OpenTofu IaC plus GitOps manifests and Bash scripts, not application
code. Use `tofu` (>= 1.9), not Terraform. The flat root is `tofu/`; all Helm
releases are in `platform.tf`, with chart values in `tofu/values/`. Argo CD,
not OpenTofu, applies `gitops/`. When docs disagree, trust the `.tf` files,
`tofu.auto.tfvars.example` and `gitops/`.

## Checks and conventions

- Before committing, run `tofu fmt -recursive` in `tofu/`. CI pins OpenTofu
  1.13.1 and runs `tofu init -backend=false` and `tofu validate -no-color`.
- CI also runs tflint v0.64.0, ShellCheck, offline shell tests, yamllint,
  Kustomize builds, Helm lint/template for every local chart and CI fixture,
  Trivy config scan (HIGH/CRITICAL), and Markdown lint. See `.github/workflows/ci.yml`.
- No Makefiles. Tasks are short, ShellCheck-clean Bash scripts (`set -euo
  pipefail`) or part of OpenTofu. Commits must be signed off (`git commit -s`).
- CODEOWNERS is `@idvoretskyi`; Dependabot prefixes are `deps(terraform)` and
  `deps(actions)`. CI runs on pushes to `main` and pull requests.
- Live checks from the root: `scripts/status.sh`, `scripts/chat.sh "prompt"`,
  and `scripts/ui.sh argocd|grafana|prometheus|model`. `scripts/gpu-test.sh`
  needs a free GPU; see `docs/operations.md`.

## State and access

- Linode authentication uses the default user in `~/.config/linode-cli` first,
  parsed with HCL `file()`/`regex()` so the token is not stored in state; if
  absent, the provider uses `LINODE_TOKEN`. There is no token tfvars entry.
- Real `*.tfvars`, state and kubeconfigs are git-ignored; `.terraform.lock.hcl`
  is tracked. Copy the example to `tofu/tofu.auto.tfvars`, which is loaded
  automatically. State contains credentials and must be protected.
- Apply merges the kubeconfig into `~/.kube/config` using `kubectl`; set
  `merge_kubeconfig = false` to skip. Apply does not wait for the model:
  Argo CD subsequently pulls the image and ~18 GB of weights, possibly taking
  hours. Check `kubectl get isvc -n vllm`.
- Argo CD anonymously syncs `gitops_path` from `gitops_repo_url` at
  `gitops_target_revision` (default `main`). Push GitOps changes; set a branch
  revision in tfvars to test one before merging.
- The control-plane ACL in `cluster.tf`, not the node Cloud Firewall, protects
  the Kubernetes API. The Gateway defaults to ClusterIP. Model, Argo CD and
  Grafana endpoints lack internet-ready authentication; use port-forwarding.
- `checks.tf` warnings are non-blocking: unknown regional GPU availability,
  a disabled GPU pool, a public Gateway and an API open to `0.0.0.0/0`.

## Cluster invariants

- `system_node_type` must differ from `gpu_node_type`. The default system node
  is `g6-standard-4` (8 GB); the platform does not fit `g6-standard-2`.
- Two fixed-size pools; autoscaling is disabled. `gpu_enabled = false` removes
  the GPU pool and leaves the model Pending. The GPU pool has taint
  `nvidia.com/gpu=present:NoSchedule`. Platform workloads select
  `nodepool.lke/role=system`; GPU workloads need the matching toleration,
  `nodepool.lke/role=gpu` and an `nvidia.com/gpu` limit.
- LKE already supplies the NVIDIA driver, toolkit and runtime. HAMi advertises
  the device, schedules GPU pods and exposes metrics; its device plugin runs
  only on GPU nodes. HAMi's admission webhook needs cert-manager and sets
  `schedulerName: hami-scheduler`. There is no GPU Operator or DCGM exporter.
- One whole GPU by default (`deviceSplitCount: 1`). Keep the model's `Recreate`
  strategy; surge pods cannot get a second GPU. `scripts/gpu-up.sh` recreates
  the unscheduled model pod after the device is advertised to avoid HAMi backoff.
- Destroy/recreate or use the GPU pool scripts to manage cost. Default
  monitoring storage class `linode-block-storage` deletes volumes; `-retain`
  keeps billing. PVC classes are immutable. The variable accepts only those two
  classes, so old retained PVCs need the retained value or recreation.
- KServe's chart hardcodes GatewayClass `envoy`. Its `kserve` namespace has a
  `control-plane` label that skips KServe webhooks; model resources must live
  in `local.model_namespace` (`vllm`), not `kserve`.
- The Standard-mode model is `coder`, a KServe `InferenceService` using the
  `kserve-llamacpp-cuda` runtime. Scripts, PodMonitor, `locals.tf` and OpenCode
  example depend on that name. Host routing is `<name>-<namespace>.kserve.local`.
  Weights downloaded with `-hf` use node-local `hostPath` and vanish with the node.
- llama-server `--fit` needs to choose VRAM placement: never set `-ngl`, `-ot`,
  `--cpu-moe` or `--n-cpu-moe`. `--lazy-mode on` keeps Qwen4's n-gram table off
  GPU. Keep a dated `server-cuda-bNNNN` image and bump the runtime chart version
  when its template changes.
- The unused LLMInferenceService/vLLM path remains installed. Its controller,
  CRDs and config presets use KServe's pinned chart version. Its upstream vLLM
  uses `VLLM_ADDITIONAL_ARGS` and routes `/<namespace>/<name>/v1/...`; without a
  wired `router.scheduler` there is no endpoint picker. Presets must be destroyed
  after the controller; `terraform_data.llmisvc_config_guard` strips their
  finalizers between those steps. The Application depends on KServe so Argo CD
  can delete workloads while controllers still run. See
  `scripts/strip-llmisvc-finalizers.sh`.
- Optional S3 credentials create `vllm/model-s3`; the GitOps `model` ServiceAccount
  references it. The external bucket survives destroy. Never commit the keys.

## Adding platform components

- Keep one flat root without modules. Add a `helm_release` in `platform.tf`
  and values in `tofu/values/`; pin platform pods to the system pool. Versions
  belong in `local.chart_versions`; variables are for settings people vary.
  Do not add `install_*` toggles.
- Custom resources whose CRDs come from this stack (GatewayClass, EnvoyProxy,
  Argo CD Applications) belong in a local chart and a dependent Helm release,
  not `kubernetes_manifest` (which cannot plan before CRDs exist). Add a
  representative `ci/*-values.yaml` fixture.
- Every Helm release is atomic; use `local.helm_timeout` (600s), except the
  monitoring stack (900s).
