# AGENTS.md

OpenTofu IaC repo plus GitOps manifests and a few bash scripts, **no
application code**. The platform is one flat OpenTofu root in `tofu/`
(`platform.tf` holds every Helm release; chart values live in
`tofu/values/`). The model workload lives in `gitops/` and is applied by Argo
CD, not by OpenTofu. The CLI is `tofu` (OpenTofu >= 1.9), **not** `terraform`.
When code and prose disagree, the `.tf` files, `tofu/tofu.auto.tfvars.example`
and `gitops/` are the source of truth.

## Commands (run from `tofu/`)

- Always run `tofu fmt -recursive` before committing — CI gate
  `tofu fmt -check -recursive` fails on any unformatted file.
- CI validates with no backend and no cloud creds:
  `tofu init -backend=false` then `tofu validate -no-color`. CI pins OpenTofu
  `1.13.1` and tflint `v0.64.0`; other local versions may format or lint
  differently.
- Other CI gates (`.github/workflows/ci.yml`): `tflint --recursive`
  (config `tofu/.tflint.hcl`), `shellcheck` on `scripts/` and `tofu/scripts/`,
  a `gitops` job (yamllint on `gitops/`, `tofu/values/` and the local charts;
  `kubectl kustomize` on every Kustomize dir; `helm lint` + `helm template` on
  every `tofu/charts/*`, also with each `ci/*-values.yaml`), Trivy IaC scan on
  `tofu/` (fails on HIGH/CRITICAL), markdownlint on `**/*.md` (config
  `.markdownlint.json`).
- Live cluster, from the repo root: `scripts/status.sh` (health),
  `scripts/chat.sh "prompt"` (model smoke test), `scripts/ui.sh argocd|grafana|prometheus|model`.
- `scripts/gpu-test.sh` only schedules when no InferenceService holds the GPU
  (see below; README "Scheduling" says how to free it).
- There are no Makefiles. Keep it that way: a task is a short bash script in
  `scripts/` (with `set -euo pipefail`, shellcheck-clean) or part of OpenTofu.

## Local apply quirks

- Auth: the `linode` provider resolves its token from the default user in
  `~/.config/linode-cli` if present (parsed with plain HCL `file()`/`regex()`
  in `locals.tf` — deliberately not a data source, so it's never persisted to
  state), else falls back to its own `LINODE_TOKEN` environment variable
  lookup. The linode-cli config takes priority over `LINODE_TOKEN` when both
  are present. There is no tfvars entry for the token.
- `tofu apply` runs a `local-exec` that merges the kubeconfig into
  `~/.kube/config` (requires `kubectl` on PATH). Set `merge_kubeconfig = false`
  to skip (CI / externally managed kubeconfig).
- `tofu apply` does **not** wait for the model. Argo CD syncs the
  InferenceService afterwards; its first start pulls the llama.cpp image and
  ~32 GB of GGUF from Hugging Face (can take hours). Check with `kubectl get isvc -n vllm`.
- Argo CD syncs `gitops_path` from `gitops_repo_url` at
  `gitops_target_revision` (default `main`), anonymously. Changes to `gitops/`
  only reach the cluster once pushed; to test a branch, set
  `gitops_target_revision` to it in `tofu.auto.tfvars`.
- Git-ignored: `*.tfvars`, `*.tfstate*`, `kubeconfig*.yaml`. `.terraform.lock.hcl`
  **is tracked** — do not gitignore it. Put real config
  in `tofu/tofu.auto.tfvars` (copy from `tofu.auto.tfvars.example`); OpenTofu
  loads `*.auto.tfvars` by itself, so no `-var-file` is needed.

## Non-obvious constraints (easy to break)

- `system_node_type` must differ from `gpu_node_type` (`variables.tf`): pool
  outputs match pools by instance type, so identical types break those outputs.
- Default `system_node_type` is `g6-standard-4` (8 GB). The platform (monitoring,
  cert-manager, Envoy Gateway, KServe, Argo CD) does not fit `g6-standard-2`.
- Cost is managed by destroying and recreating the cluster (`tofu destroy` /
  `tofu apply`). There are no suspend/resume scripts. Monitoring volumes use
  `monitoring_storage_class` = `linode-block-storage` (deleted with the PVC),
  so destroy leaves no volumes. A PVC's class is immutable: clusters created
  with the old `-retain` default must set that value or be recreated (README
  "Upgrading an existing cluster"). The variable only accepts
  `linode-block-storage` or `linode-block-storage-retain`.
- Two fixed-size pools (`system`, `gpu`); autoscaling is intentionally disabled.
  `gpu_enabled = false` removes the GPU pool (`scripts/gpu-down.sh`); the model
  then stays Pending and `local.gpu_pool` is null, so use `try()` on it.
  The GPU pool is always tainted `nvidia.com/gpu=present:NoSchedule`; system
  workloads are pinned via `nodepool.lke/role=system` in `tofu/values/`. GPU workloads must add the matching toleration,
  a `nodepool.lke/role: gpu` selector and an `nvidia.com/gpu` limit.
- One GPU, whole-card by default: HAMi (`values/hami.yaml`, `deviceSplitCount: 1`)
  advertises the card once, so the InferenceService takes all of it and any
  other `nvidia.com/gpu` pod is rejected at admission (`UnexpectedAdmissionError`). Its `deploymentStrategy` is
  `Recreate` because a surge pod would need a second GPU; keep that when
  editing `gitops/vllm/inferenceservice.yaml`.
- HAMi's admission webhook sets `schedulerName: hami-scheduler` on every pod
  that requests `nvidia.com/gpu` and its cert comes from cert-manager, so HAMi
  `depends_on` cert-manager. Its device plugin only runs on `nodepool.lke/role=gpu`.
- KServe's chart hardcodes `gatewayClassName: envoy` for the Gateway it creates
  (`createGateway`), so the GatewayClass in `platform.tf` must stay named
  `envoy`.
- The `kserve` namespace is labelled `control-plane`; KServe's webhooks skip it,
  so InferenceServices and LLMInferenceServices must never go there. The model namespace is
  `local.model_namespace` (`vllm`), not a variable.
- The model is a KServe `InferenceService` (Standard mode) on the custom
  `ClusterServingRuntime` `kserve-llamacpp-cuda` (llama-server CUDA; chart
  `tofu/charts/kserve-runtimes`, installed by `helm_release.kserve_runtimes`).
  Weights are pulled with `-hf` into the Block Storage PVC `model-cache`
  (`platform.tf`, not `gitops/`, so Argo CD's prune can't delete it); its n-gram table is mmap'd (16 GB host RAM, 12Gi pod limit).
  The route is host-based: `<name>-<namespace>.kserve.local`.
- The Kubernetes API is protected by the control plane ACL in `cluster.tf`, not by
  the Cloud Firewall, which only covers the nodes.
- Tailscale resources have `count` on `local.tailscale_enabled` (both
  `tailscale_oauth_*` set). Its Ingress targets its own Service, because KServe's
  HTTPRoute only matches the `kserve.local` host. Keep the Ingress dependent on
  the operator release, or destroy leaves its finalizer and tailnet device behind.
- vRAM placement is left to llama-server's `--fit` (runtime template). It gives
  up, and the model may then not fit, if `-ngl`, `-ot`,
  `--cpu-moe` or `--n-cpu-moe` is set anywhere. `--lazy-mode on` already keeps the
  n-gram table off the GPU.
- Bump `version` in `tofu/charts/kserve-runtimes/Chart.yaml` when its template
  changes, or Helm does not upgrade the release.
- Keep the llama.cpp image pinned to a dated tag (`server-cuda-bNNNN`, published
  daily, not for every llama.cpp release).
- The unused `LLMInferenceService` path (v1alpha2, llm-d) is kept installed: the controller
  runs upstream vLLM from the `ghcr.io/llm-d/llm-d-cuda` image that KServe's
  `LLMInferenceServiceConfig` presets pin, so no runtime or image is set here.
  vLLM flags go in the `VLLM_ADDITIONAL_ARGS` env var. Its CRDs and controller
  are the `kserve-llmisvc-*` charts, same version as `chart_versions.kserve`
  (`kserve-runtime-configs` installs the LLMInferenceServiceConfig presets; `kserve-llmisvc-resources` runs with `createSharedResources: false`, the rest
  comes from `kserve-resources`). The route is `/<namespace>/<name>/v1/...` on
  the Gateway. Without a `router.scheduler` there is no llm-d endpoint picker
  (it needs the Gateway API Inference Extension wired into Envoy Gateway).
  Keep `<ver>` of the storage-initializer image in `gitops/vllm/README.md` in
  step with `chart_versions.kserve`.
- Destroy order matters: `helm_release.applications` depends on KServe (via
  `helm_release.kserve_llmisvc`) so the `vllm` Application (with Argo CD's resources
  finalizer) and its LLMInferenceService are deleted while KServe still runs.
  `runtime_configs` must be destroyed after `kserve_llmisvc` (its webhook
  refuses to delete the well-known configs), but then no controller removes its
  finalizers, so `terraform_data.llmisvc_config_guard` strips them on destroy
  (`scripts/strip-llmisvc-finalizers.sh`).
- The model weights are read from an Object Storage bucket (`s3://` in
  `gitops/vllm/inferenceservice.yaml` if an `s3://` storageUri is used), created outside OpenTofu so
  `tofu destroy` keeps them. OpenTofu owns the `vllm` namespace and the Secret
  `model-s3` (KServe's `serving.kserve.io/s3-*` annotations); the pod uses the
  ServiceAccount `model` from `gitops/vllm/`. Keys live in the git-ignored
  `tofu.auto.tfvars`.
- `scripts/gpu-up.sh` deletes the Pending model pod once the GPU is advertised:
  HAMi's scheduler rejects it before the device plugin registers, and the
  scheduler then backs off ~5 min.
- The Envoy proxy Service is ClusterIP unless `gateway_service_type =
  "LoadBalancer"`. The model endpoint, Argo CD and Grafana have no
  authentication suitable for the internet: keep them behind `kubectl port-forward` or
  Tailscale.
- `checks.tf` uses OpenTofu `check` blocks (>= 1.9) for **non-blocking**
  advisory warnings — currently: a GPU plan not offered in the chosen region,
  a public (LoadBalancer) Gateway, a Kubernetes API open to `0.0.0.0/0`, and
  `gpu_enabled = false` (model stays Pending). Warnings, not failures.

## GPU node image (LKE)

- LKE GPU nodes ship the NVIDIA driver, container toolkit and a containerd
  `nvidia` runtime, so nothing is installed on the node. HAMi's device plugin
  (`values/hami.yaml`) advertises `nvidia.com/gpu`; GPU pods run with the
  `nvidia` RuntimeClass, which HAMi creates (`createRuntimeClass`). There is no
  NVIDIA GPU Operator, so no DCGM exporter; GPU metrics come from HAMi's
  ServiceMonitors (`prometheus.enabled`).

## Layout conventions

- One flat root, no modules (they were removed: seven modules of boilerplate
  around one `helm_release` each). Add a component as a `helm_release` in
  `platform.tf` plus a file in `tofu/values/` (a `.yaml`, or `.yaml.tftpl` only
  if it needs variables). Pin it to the system pool with
  `nodepool.lke/role: system` in its values.
- Chart versions live in `local.chart_versions` (`locals.tf`). Everything people
  vary is a variable in `variables.tf`, kept to a handful; everything else is an
  opinionated default in `locals.tf`. Do not add `install_*` toggles.
- Custom resources whose CRDs are installed by the same stack (GatewayClass,
  EnvoyProxy, Argo CD Applications) go in a local chart under `tofu/charts/`,
  installed by a second `helm_release` that `depends_on` the first. Don't use
  `kubernetes_manifest` for them: it can't plan before the CRD exists, which
  breaks the first apply. Give each chart a `ci/*-values.yaml` so CI renders it
  with representative input.
- Every Helm release is `atomic = true`; timeouts are `local.helm_timeout`
  (600 s; the monitoring stack 900 s).
- `moved.tf` maps the old `module.*` addresses to the flat ones for states created
  before the refactor. Leave it until you are sure no such state remains.

## Conventions

- Single owner `@idvoretskyi` (CODEOWNERS). CI runs on PRs to `main` and on pushes to it.
- Dependabot commit prefixes: `deps(terraform)`, `deps(actions)`.
- Every commit needs a DCO `Signed-off-by` trailer (the DCO check fails the
  PR otherwise): commit with `git commit -s`, or fix a branch with
  `git rebase --signoff <base>`.
