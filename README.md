# Akamai LKE + KServe GPU Reference Architecture

[![CI](https://github.com/idvoretskyi/akamai-lke-gpu-cluster/actions/workflows/ci.yml/badge.svg)](https://github.com/idvoretskyi/akamai-lke-gpu-cluster/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![OpenTofu](https://img.shields.io/badge/OpenTofu-%3E%3D1.9-844FBA?logo=opentofu&logoColor=white)](https://opentofu.org)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-v1.36-326CE5?logo=kubernetes&logoColor=white)](https://kubernetes.io)

A baseline for serving LLMs on Akamai (Linode) Kubernetes Engine with
[KServe](https://kserve.github.io/website/) and [llama.cpp](https://github.com/ggml-org/llama.cpp):
one LKE cluster on the cheapest single-GPU plan (NVIDIA RTX 4000 Ada, 20 GB),
the platform installed by OpenTofu, and the model itself delivered by
[Argo CD](https://argo-cd.readthedocs.io/) from this repository. Everything is
open source from the CNCF and Linux Foundation ecosystems; destroy it when you
are done.

## Architecture

```text
                       ┌──────────────────────── LKE cluster ────────────────────────┐
 you ── Tailscale ────►│ system pool (g6-standard-4)          GPU pool (RTX 4000 Ada) │
   or kubectl          │  Tailscale proxy (optional) ────────► llama-server           │
   port-forward        │                                      taint nvidia.com/gpu    │
                       │  Envoy Gateway ── Gateway ─HTTPRoute─► InferenceService    │
                       │  (Gateway API)   kserve-ingress-       "qwen4-35b-a3b"       │
                       │                  gateway               llama-server (CUDA),  │
                       │                                         Qwen4 UD-Q3_K_XL GGUF│
                       │  KServe controllers (Standard mode) ─► Deployment/Service    │
                       │  cert-manager (KServe + HAMi webhook TLS)                    │
                       │  Argo CD ◄── gitops/vllm in Git                              │
                       │  Prometheus + Grafana ◄── HAMi GPU metrics, ServiceMonitors  │
                       │  metrics-server, HAMi scheduler                              │
                       └──────────────────────────────────────────────────────────────┘
```

| Layer | Component | Project | Managed by |
|---|---|---|---|
| Infrastructure | LKE cluster, node pools, Cloud Firewall | Akamai | OpenTofu |
| GPU | [HAMi](https://project-hami.io/) (device plugin, scheduler, GPU metrics) | CNCF sandbox | OpenTofu |
| Ingress | [Envoy Gateway](https://gateway.envoyproxy.io/) + Gateway API | CNCF (Envoy) / Kubernetes SIG | OpenTofu |
| Private access | [Tailscale operator](https://tailscale.com/docs/kubernetes-operator) (optional) | Tailscale | OpenTofu |
| Serving | [KServe](https://kserve.github.io/website/) Standard mode (`InferenceService` and `LLMInferenceService`) + [cert-manager](https://cert-manager.io/) | CNCF incubating / graduated | OpenTofu |
| Inference engine | [llama.cpp](https://github.com/ggml-org/llama.cpp) `llama-server` (CUDA) via the custom `ClusterServingRuntime` `kserve-llamacpp-cuda` ([`tofu/charts/kserve-runtimes`](tofu/charts/kserve-runtimes/)) | ggml-org | KServe |
| Model | `InferenceService` `qwen4-35b-a3b` serving `unsloth/Qwen4-35B-A3B-GGUF:UD-Q3_K_XL` | | **Argo CD** (`gitops/vllm`) |
| GitOps | [Argo CD](https://argo-cd.readthedocs.io/) | CNCF graduated | OpenTofu |
| Observability | [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts), [Metrics Server](https://github.com/kubernetes-sigs/metrics-server) | CNCF / Kubernetes SIG | OpenTofu |

The split is deliberate: OpenTofu owns the platform (things you install once
per cluster), Argo CD owns the workloads (things you change often). Swapping
the model is a Git commit, not a `tofu apply`.

## The serving story

- **KServe Standard mode.** No Knative or Istio: an `InferenceService` or
  `LLMInferenceService` becomes a plain Deployment and Service, plus an
  `HTTPRoute` on the shared `kserve-ingress-gateway`. This is KServe's
  recommended mode for generative workloads.
- **llama-server instead of vLLM.** On one 20 GB RTX 4000 Ada, GGUF quantisation
  (`UD-Q3_K_XL`) is what lets a 35B-A3B model run at all, and llama.cpp can keep
  the large per-layer token embedding (n-gram) table in host RAM
  (`--load-mode mmap`, `--lazy-mode on`, no
  `--mlock`), which vLLM cannot. vLLM FP8 is the better choice when scaling to
  2x+ RTX 4000 Ada or an RTX PRO 6000. The `kserve-llmisvc-*` charts stay
  installed (unused), so switching back to an `LLMInferenceService` is a
  change in `gitops/vllm/` only.
- **How Qwen4 fits `g2-gpu-rtx4000a1-s`** (20 GB vRAM, 16 GB host RAM). The
  `UD-Q3_K_XL` weights (19.4 GB file) go on the GPU as far as they fit:
  `--fit` measures the free vRAM at startup and leaves the remaining MoE experts
  in host RAM. The ~11.5 GB n-gram table (second file) is memory-mapped from a
  Block Storage volume (PVC `model-cache`, mounted at `/root/.cache/huggingface`,
  also `HF_HOME`) and paged in by the Linux page cache, so the pod needs only
  4Gi requested / 12Gi limit. The first start downloads ~32 GB from Hugging Face and can take
  well over an hour when Hugging Face throttles (a single stream was ~2 MB/s; parallel ranged `curl`s inside the pod were far faster); the volume survives pod restarts and GPU node
  replacement (`gpu-down.sh`/`gpu-up.sh`), but not `tofu destroy`.
- **GPU layer.** HAMi advertises the card and schedules GPU pods. It runs with
  `deviceSplitCount: 1` (whole card); raise it to share the GPU.
- **Private by default.** The Envoy proxy behind the Gateway is a ClusterIP
  service. Requests reach it through `kubectl port-forward`; KServe routes on
  the host `<name>-<namespace>.kserve.local`, so send that `Host` header:

```bash
kubectl port-forward -n envoy-gateway-system \
  "$(kubectl get svc -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=kserve-ingress-gateway -o name)" 8080:80 &
curl -s http://localhost:8080/v1/chat/completions \
  -H 'Host: qwen4-35b-a3b-vllm.kserve.local' -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"Hello"}]}'
curl -s http://localhost:8080/metrics -H 'Host: qwen4-35b-a3b-vllm.kserve.local'
```

An earlier measurement (`de-fra-2`, 19 Oct 2026, KServe v0.21.0 with the llm-d
CUDA image, so a previous model on vLLM, not Qwen4): a single stream decoded
~33 tokens/s (293 tokens in 8.8 s, through the Gateway).

## Quick start

You need [OpenTofu](https://opentofu.org) >= 1.9, `kubectl`, `curl`, `jq` and a Linode
account. Authenticate with `linode-cli configure` (or `export LINODE_TOKEN=...`).

```bash
git clone https://github.com/idvoretskyi/akamai-lke-gpu-cluster && cd akamai-lke-gpu-cluster/tofu
cp tofu.auto.tfvars.example tofu.auto.tfvars   # set the two required values
tofu init
tofu apply
```

That is the whole install: about 15-20 minutes for the cluster and platform.
OpenTofu loads `tofu.auto.tfvars` by itself, so there is no `-var-file`, and
your kubeconfig is merged into `~/.kube/config` for you. Argo CD then deploys
the model; its first start pulls ~7 GB of image and ~32 GB of weights, which can
take over an hour. Then, from the repository root:

```bash
cd ..
scripts/status.sh                 # everything healthy? is the model READY?
scripts/chat.sh "What is the Gateway API?"
```

| Script | What it does |
|---|---|
| `scripts/status.sh` | nodes, model, Argo CD app, gateway, and any unhealthy pod |
| `scripts/chat.sh "prompt"` | opens a port-forward to the private Gateway, asks the model, closes it |
| `scripts/bench.sh` | measures decode and prompt speed, and the memory in use |
| `scripts/ui.sh argocd\|grafana\|prometheus\|model` | UI or the model API on localhost (login printed); Ctrl-C to stop |
| `scripts/gpu-test.sh` | raw `nvidia-smi` in a CUDA pod (needs a free GPU, see Scheduling) |

They are plain bash around `kubectl`, `curl` and `jq`; read them, they are short.
`tofu output next_steps` prints the same list.

The endpoint is OpenAI-compatible. `chat.sh` opens a throwaway port-forward for
one request; for your own client, keep one open with `scripts/ui.sh model` and
use base URL `http://localhost:8080/v1` with header `Host: qwen4-35b-a3b-vllm.kserve.local`,
model `qwen4-35b-a3b` and any API key.

## Private access over Tailscale

Optional. Gives the model a stable HTTPS address that only devices on your
[Tailscale](https://tailscale.com) network can reach, so laptops, phones and
other servers need no `kubectl`. Nothing is exposed to the internet.

1. In the Tailscale admin console, enable MagicDNS and HTTPS certificates, and
   add the operator's tags to the access controls:

   ```json
   "tagOwners": {
     "tag:k8s-operator": [],
     "tag:k8s": ["tag:k8s-operator"]
   }
   ```

2. Create an OAuth client with write access to **Services**, **Devices / Core**
   and **Auth Keys**, with the tag `tag:k8s-operator`.
3. Put its ID and secret in `tofu.auto.tfvars` as `tailscale_oauth_client_id`
   and `tailscale_oauth_client_secret`, and run `tofu apply`.
4. Get the address and try it from a device on the tailnet. Use the host name that
   the first command prints, here and in the clients below: Tailscale picks another
   one if `lke-llm` is already taken on your tailnet. The first request
   can take a while, because the certificate is issued then:

   ```bash
   kubectl get ingress -n vllm
   curl -s https://lke-llm.<tailnet>.ts.net/v1/models
   ```

The model has no login of its own: every device your access controls let reach
`tag:k8s` can use it. If other people share your tailnet, restrict that tag.

To switch to a different OAuth client later, comment out both values and apply,
then set the new ones and apply again. Tailscale requires reinstalling the
operator for this; updating the Secret alone is not enough.

The path goes straight to llama-server, not through Envoy,
because KServe's route only matches the `kserve.local` host name.

### Clients

- **[OpenCode](examples/opencode/opencode.json):** set `LKE_LLM_URL`
  (`https://lke-llm.<tailnet>.ts.net`) and point `OPENCODE_CONFIG` at the file.
- **[Open WebUI](examples/open-webui/compose.yaml):** for phones and browsers.
  Run it on an always-on machine on the tailnet rather than in this cluster: the
  system node has little memory to spare, and chat history then survives
  `tofu destroy`.

## Performance tuning

The settings aim for the most speed on the smallest GPU plan. They follow from
llama.cpp's code and published measurements, **not from a benchmark on this
cluster**, so measure before relying on them:

```bash
scripts/bench.sh   # decode speed, prompt speed, vRAM and host memory in use
```

| Setting | Why |
|---|---|
| `UD-Q3_K_XL` | Smaller than `UD-IQ4_XS`, so more experts stay on the GPU. JetBrains [picked it out of 67 builds](https://blog.jetbrains.com/junie/2026/12/qwen4-35b-junie-local/) and saw no loss against the full-precision model in its 100-task coding benchmark |
| `--fit on`, 512 MiB reserve | Picks the GPU/CPU split at startup, so it also adapts to another GPU, context size or model |
| 64k context, 8-bit KV cache | Cheap on this model, because only 10 layers keep a KV cache: ~0.65 GiB for 64k, ~1.3 GiB for 128k |
| `--no-mmproj-offload` | Image input stays available but runs on the CPU |
| `--cache-ram 2048` | Keeps saved prompts from filling the pod's memory limit |

Worth trying next, one at a time, with `scripts/bench.sh` before and after:

- **Speculative decoding.** Uncomment the `draft-dflash2` lines in
  `gitops/vllm/inferenceservice.yaml`. It can speed up code generation a lot, but
  the drafter takes vRAM from the experts.
- **Expert cache.** If many experts end up in host RAM, add `--moe-cache-mib 1024`:
  it keeps the busiest ones on the GPU. It is not worth its vRAM when only a layer
  or two is left out.

## Changing the model (GitOps)

The bootstrap Application `vllm` syncs [`gitops/vllm`](gitops/vllm/) from
`gitops_repo_url` at `gitops_target_revision`, with automated prune and
self-heal. To serve something else:

1. Fork the repository and set `gitops_repo_url` to the fork (Argo CD reads it
   anonymously, so it must be public, or add repo credentials to Argo CD).
2. Edit [`gitops/vllm/inferenceservice.yaml`](gitops/vllm/inferenceservice.yaml):
   the `-hf <org>/<repo>:<quant>` argument (any GGUF that fits the 20 GB card).
3. Commit and push. Argo CD recreates the model pod with the new model
   (it polls Git about every 3 minutes; watch with `scripts/status.sh`).

Gated models (Llama, Gemma) need a Hugging Face token; see
[`gitops/vllm/README.md`](gitops/vllm/README.md). To test changes on a
branch first, set `gitops_target_revision` to the branch name.

## Scheduling

- Pools are labelled `nodepool.lke/role=system|gpu`; every platform component
  is pinned to the system pool.
- The GPU pool always carries the taint
  `nvidia.com/gpu=present:NoSchedule`. GPU workloads need this toleration, a
  `nodepool.lke/role: gpu` selector and an `nvidia.com/gpu` limit, as the
  InferenceService does ([`gitops/vllm/inferenceservice.yaml`](gitops/vllm/inferenceservice.yaml)).
- The InferenceService holds the only GPU. Other GPU pods (such as
  `scripts/gpu-test.sh`) fail to start ("requested number of devices unavailable") until it is removed or a second GPU node
  is added (`gpu_node_count = 2`). Scaling the model down does not work, because
  KServe and Argo CD put it back. To free the GPU, delete the Argo CD
  application (`kubectl delete application vllm -n argocd`, whose finalizer
  removes the InferenceService), run the test, then restore with
  `cd tofu && tofu apply -replace=helm_release.applications`: a plain `tofu
  apply` sees no change. Tested: the model is back in about 3 minutes.
- LKE GPU nodes already ship the NVIDIA driver, container toolkit and an
  `nvidia` containerd runtime, so HAMi installs neither; it only runs the
  device plugin and scheduler. To share the one GPU between the model and other
  pods, set `devicePlugin.deviceSplitCount` in `tofu/values/hami.yaml` and
  give each pod a `nvidia.com/gpumem` limit.

## Configuration

The few settings people change are variables, listed in
`tofu/tofu.auto.tfvars.example` (two are required: `allowed_kubectl_ips` and `grafana_admin_password`). Everything else, such
as chart versions, CIDRs, volume sizes and tags, is an opinionated default in
`tofu/locals.tf`.

| Variable | Default | Notes |
|---|---|---|
| `region` | `de-fra-2` | must offer the RTX 4000 Ada plan |
| `kubernetes_version` | `1.36` | LKE retires old versions; bump it when it does |
| `gpu_node_type` | `g2-gpu-rtx4000a1-s` | see "GPU node size" |
| `gpu_node_count` | `1` | the model takes a whole GPU; more nodes for other GPU pods |
| `gpu_enabled` | `true` | `false` removes the GPU pool (see "Cost") |
| `model_s3_access_key`, `model_s3_secret_key` | empty | read-only key for the weights bucket (see "Cost") |
| `system_node_type` | `g6-standard-4` | 8 GB; must differ from `gpu_node_type` |
| `allowed_kubectl_ips` | **required** | who can reach the Kubernetes API (control plane ACL) |
| `tailscale_oauth_client_id`, `tailscale_oauth_client_secret` | empty | set both for private access over Tailscale |
| `gateway_service_type` | `ClusterIP` | `LoadBalancer` = public, unauthenticated NodeBalancer |
| `gitops_repo_url`, `gitops_target_revision` | this repo, `main` | where Argo CD gets the model |
| `grafana_admin_password` | **required** | at least 12 characters |
| `monitoring_storage_class` | `linode-block-storage` | see "Upgrading an existing cluster" |
| `merge_kubeconfig` | `true` | merge the kubeconfig into `~/.kube/config` |
| `cluster_name_prefix` | your username | cluster label is `<prefix>-lke-gpu` |

Advisory `check` blocks print warnings (never failures): a GPU plan that is not
offered in the region, a missing GPU pool, a public Gateway, and a Kubernetes
API open to the whole internet.

### GPU node size

`g2-gpu-rtx4000a1-m` is the same GPU with 8 vCPUs and 32 GB RAM instead of 4 and
16 GB, for ~$489/month instead of ~$380. Part of the model runs from host RAM, so
the extra memory avoids disk reads. To use it, set `gpu_node_type`, and raise the
pod's memory limit in `gitops/vllm/inferenceservice.yaml` (for example to
`28Gi`): the page cache counts towards that limit. Changing the type replaces
the GPU node.

## Cost

| Resource | Approx. cost |
|---|---|
| GPU node (`g2-gpu-rtx4000a1-s`) | ~$0.52/hr (~$380/month) |
| System node (`g6-standard-4`) | ~$48/month |
| Volumes (model 50 Gi, Prometheus 15 Gi, Grafana 5 Gi) | ~$7/month |
| NodeBalancer (only with `gateway_service_type = "LoadBalancer"`) | ~$10/month |

About $435/month if left running; billing stops when the cluster is
destroyed. Costs are approximate, see
[Linode pricing](https://www.linode.com/pricing/).

```bash
cd tofu && tofu destroy   # stop paying
cd tofu && tofu apply     # bring it back
```

To keep the cluster and pay only for the system node (~$55/month), remove just
the GPU pool and add it back when needed. The model stays Pending meanwhile:

```bash
scripts/gpu-down.sh   # gpu_enabled=false
scripts/gpu-up.sh     # gpu_enabled=true, waits for the model to be Ready
```

All volumes use the `linode-block-storage` class, so `tofu destroy` deletes them
too, the model weights included. `gpu-down.sh` keeps them.

### Model weights in Object Storage

By default, the model downloads from Hugging Face (`-hf
unsloth/Qwen4-35B-A3B-GGUF:UD-Q3_K_XL` in
`gitops/vllm/inferenceservice.yaml`), so no Object Storage bucket or S3 keys
are required.

To mirror the GGUF in Object Storage, create a bucket and read/write + read-only
keys once (outside OpenTofu). Replace `my-lke-model-weights-a1b2c3` below with
a globally unique bucket name:

```bash
# Replace the example bucket name with a globally unique name.
# bucket (this linode-cli has no bucket command; use the API) and two keys
curl -X POST https://api.linode.com/v4/object-storage/buckets \
  -H "Authorization: Bearer $LINODE_TOKEN" -H "Content-Type: application/json" \
  -d '{"label":"my-lke-model-weights-a1b2c3","region":"de-fra-2","acl":"private"}'
linode-cli object-storage keys-create --label weights-rw \
  --bucket_access.bucket_name my-lke-model-weights-a1b2c3 --bucket_access.region de-fra-2 \
  --bucket_access.permissions read_write   # to upload
linode-cli object-storage keys-create --label weights-ro \
  --bucket_access.bucket_name my-lke-model-weights-a1b2c3 --bucket_access.region de-fra-2 \
  --bucket_access.permissions read_only    # for the cluster
```

Upload the files from `unsloth/Qwen4-35B-A3B-GGUF` under a prefix such as
`Qwen4-35B-A3B-GGUF/` with any S3 client (endpoint
`https://de-fra-1.linodeobjects.com`; with boto3 set
`request_checksum_calculation="when_required"`).

Then in `gitops/vllm/inferenceservice.yaml`:

- set `spec.predictor.model.storageUri` to
  `s3://my-lke-model-weights-a1b2c3/Qwen4-35B-A3B-GGUF`
- replace the `-hf ...` argument with `-m` and the GGUF file path under
  `/mnt/models` (for example
  `/mnt/models/Qwen4-35B-A3B-GGUF/Qwen4-35B-A3B-UD-Q3_K_XL-00001-of-00002.gguf`)

Put the read-only key in `tofu.auto.tfvars` as `model_s3_access_key` /
`model_s3_secret_key`; OpenTofu turns it into the Secret `vllm/model-s3`.
If you use `storageUri: s3://...`, add `serviceAccountName: model` back to
`inferenceservice.yaml` so KServe can read that Secret.

The bucket is created with the API region `de-fra-2`; its S3 endpoint is the
Object Storage cluster `de-fra-1`, which is what `local.model_s3_endpoint` and
the Secret's `s3-region` use.

OpenTofu now creates the `vllm` namespace. A cluster made before this change
already has it: run `tofu import kubernetes_namespace_v1.model vllm` once.

## Upgrading an existing cluster

Only for a cluster created from an older version of this repo, in the order the
changes happened:

Before `tofu apply`, update the kube-prometheus-stack CRDs. Helm does not update
existing CRDs, and this pinned version includes schema changes:

```bash
for crd in alertmanagerconfigs alertmanagers podmonitors probes prometheusagents prometheuses prometheusrules scrapeconfigs servicemonitors thanosrulers; do
  kubectl apply --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/prometheus-community/helm-charts/kube-prometheus-stack-92.10.1/charts/kube-prometheus-stack/charts/crds/crds/crd-${crd}.yaml"
done
```

1. **Modules to a flat root.** `tofu/moved.tf` maps every resource to its new
   address, so `tofu plan` shows moves and Helm upgrades with identical values,
   not a rebuild (verified on a live cluster: nothing destroyed, no pod
   restarted). Rename `tofu.tfvars` to `tofu.auto.tfvars` and delete variables
   that no longer exist (`install_*`, `*_version`, ...). The first apply also
   removes the old HAMi, Ollama, Open WebUI, Argo Workflows and OpenCost
   releases. The root keeps the otherwise unused `hashicorp/local` provider so
   OpenTofu can drop HAMi's old scratch kubeconfig from the state; without it,
   plan and apply fail with "Failed to load plugin schemas".
2. **Monitoring storage class.** Those clusters used
   `linode-block-storage-retain`, and a PVC's class is immutable, so applying the
   new default in place fails when Helm patches Grafana's PVC. Either recreate
   (`tofu destroy`, then `tofu apply`) or set `monitoring_storage_class =
   "linode-block-storage-retain"` in `tofu.auto.tfvars`.
3. **Private access.** `allowed_kubectl_ips` and `grafana_admin_password` no
   longer have defaults: set them in `tofu.auto.tfvars` before the next `tofu` command.
   - List every address you use in `allowed_kubectl_ips`. It is now enforced by
     the control plane ACL; before, it only reached the nodes' firewall, so the
     API was open to everyone. If you lock yourself out, fix the list and run
     `tofu apply -target=linode_lke_cluster.gpu_cluster`, which uses the Linode
     API.
   - Argo CD syncs `gitops/vllm` as soon as it changes in Git. The model pod then
     waits for the new volume, so the model is down until
     `tofu apply`, and then downloads ~32 GB again, onto the new volume.
   - Grafana keeps the password stored in its volume. Change it there with
     `kubectl exec -n monitoring deploy/kube-prometheus-stack-grafana -c grafana --
     grafana cli admin reset-admin-password <new password>`.
4. **Retained volumes keep billing** after their PVC is gone: Ollama's 50 Gi
   model volume (~$5/month), and the old monitoring volumes after a recreate.
   Delete the detached ones once you no longer need the data:

```bash
linode-cli volumes list --text --format id,label,size,linode_id   # empty linode_id = detached
linode-cli volumes delete <id>
```

## Security

- API token comes from `~/.config/linode-cli` or `LINODE_TOKEN`; it is never
  written to state or git. Kubeconfigs and `*.tfvars` files are git-ignored.
- The control plane ACL limits the Kubernetes API to `allowed_kubectl_ips`. A
  Linode Cloud Firewall protects the nodes and allows intra-cluster traffic.
- The model endpoint has no authentication. It stays private (ClusterIP Gateway,
  optional Tailscale address) unless you set
  `gateway_service_type = "LoadBalancer"`; put authentication in front of it
  before doing that.
- The Grafana password and the Tailscale credentials are stored
  in the OpenTofu state and in Kubernetes Secrets. Protect the state file.
- Argo CD, Grafana and Prometheus have no public endpoint; reach them with
  `kubectl port-forward`.

## Repository layout

```text
.
├── tofu/
│   ├── versions.tf  providers.tf                # providers and their versions
│   ├── cluster.tf  firewall.tf  kubeconfig.tf   # LKE cluster, pools, firewall
│   ├── platform.tf                              # every Helm release, in install order
│   ├── values/                                  # one values file per chart
│   ├── charts/                                  # 2 tiny local charts (GatewayClass, Argo CD Applications)
│   ├── variables.tf  locals.tf  outputs.tf  checks.tf  moved.tf
│   ├── scripts/merge-kubeconfig.sh              # run by tofu apply
│   └── tofu.auto.tfvars.example
├── gitops/vllm/             # the model: synced by Argo CD
├── examples/                # client configs: OpenCode, Open WebUI
├── scripts/                 # status, chat, bench, ui, gpu-test (plain bash)
├── AGENTS.md  CLAUDE.md     # contributor / agent notes (CLAUDE.md points at AGENTS.md)
└── .github/                 # CI and Dependabot
```

Contributing: see [`AGENTS.md`](AGENTS.md) (checks to run, CI gates, conventions).
Commits need a DCO sign-off (`git commit -s`).

## License

[MIT](LICENSE)
