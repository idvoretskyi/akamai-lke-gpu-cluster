# Run a coding model on Akamai LKE

[![CI](https://github.com/idvoretskyi/akamai-lke-gpu-cluster/actions/workflows/ci.yml/badge.svg)](https://github.com/idvoretskyi/akamai-lke-gpu-cluster/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![OpenTofu](https://img.shields.io/badge/OpenTofu-%3E%3D1.9-844FBA?logo=opentofu&logoColor=white)](https://opentofu.org)

> **Existing cluster?** Before syncing this version or running `tofu apply` or
> `tofu destroy`, follow the [retired serving removal procedure](docs/remove-unused-serving.md).
>
> New installations can start below.

This repository sets up a private, OpenAI-compatible coding model on an Akamai
(Linode) Kubernetes cluster. The default is Muse Glimmer 1.5 30B, running with
llama.cpp on one NVIDIA RTX 4000 Ada GPU. OpenTofu installs the cluster and
platform; Argo CD deploys the model from Git.

```text
Your computer -- port-forward --> Envoy Gateway --> llama-server + GPU
                                      KServe creates the model workload
                     OpenTofu installs the platform; Argo CD syncs the model
```

The platform also includes HAMi for GPU scheduling, cert-manager, Prometheus
and Grafana. The Gateway is private by default; the model has no authentication.

## Start here

You'll need an Akamai account, [OpenTofu](https://opentofu.org) 1.9 or later,
`kubectl`, `curl` and `jq`. Authenticate with `linode-cli configure`, or set
`LINODE_TOKEN`. If both are present, the configured linode-cli user takes
precedence.

```bash
git clone https://github.com/idvoretskyi/akamai-lke-gpu-cluster
cd akamai-lke-gpu-cluster/tofu
cp tofu.auto.tfvars.example tofu.auto.tfvars
# Edit tofu.auto.tfvars: set allowed_kubectl_ips and grafana_admin_password.
tofu init
tofu apply
```

Allow the public IP of every machine that needs Kubernetes access; avoid
`0.0.0.0/0`. The install typically takes 15–20 minutes. OpenTofu merges the
kubeconfig into `~/.kube/config` unless you opt out. Argo CD then starts the
model: the first pull is roughly 7 GB of image and 18 GB of weights, and can
take hours. The weights survive pod restarts but not replacement of the GPU
node.

From the repository root:

```bash
cd ..
scripts/status.sh
scripts/chat.sh "What is the Gateway API?"
```

## Use it

| Command | What it does |
|---|---|
| `scripts/status.sh` | Check the cluster, model, Gateway and Argo CD |
| `scripts/chat.sh "Hello"` | Ask the model through the private Gateway |
| `scripts/ui.sh model` | Open the model API on `http://localhost:8080/v1` |
| `scripts/ui.sh argocd\|grafana\|prometheus` | Open a local tunnel to a UI |
| `scripts/bench.sh` | Measure inference speed and memory |
| `scripts/gpu-test.sh` | Run `nvidia-smi` (requires a free GPU) |

For an OpenAI-compatible client, use model `coder` and any API key while
`scripts/ui.sh model` is running. An [OpenCode example](examples/opencode/opencode.json)
is included. For routing through the Gateway, model swapping, scheduling and
tuning, see the [model guide](gitops/vllm/README.md) and
[operations guide](docs/operations.md).

## Change the model

Fork this repository and set `gitops_repo_url` to your public fork. Edit
[`gitops/vllm/inferenceservice.yaml`](gitops/vllm/inferenceservice.yaml),
commit and push. Argo CD syncs the configured branch automatically; keep the
name and model alias `coder` so existing clients keep working. See the
[model guide](gitops/vllm/README.md) for sizing, gated models and an alternative
model. Changes to the runtime chart require `tofu apply` as well as a Git push.

## Cost and safety

The default cluster costs approximately **$430/month** when left running
(about $0.52/hour for the GPU node, plus the system node and volumes). Prices
and availability change; check [Akamai pricing](https://www.linode.com/pricing/).

```bash
scripts/gpu-down.sh   # remove the GPU pool; the model stays Pending
scripts/gpu-up.sh     # restore it; the weights must download again
```

To stop cluster charges, run `tofu destroy` from `tofu/`. Default monitoring
volumes are deleted; retained volumes and external buckets can still incur
charges. See [operations](docs/operations.md) before destroying or changing
storage.

The Kubernetes API ACL is configured with `allowed_kubectl_ips`. The Gateway,
Grafana and Argo CD are intended for local port-forwarding, not public access.
OpenTofu state contains sensitive data, including the Grafana password and
cluster credentials: keep it private. See the
[configuration guide](docs/configuration.md) for the available settings and
[operations](docs/operations.md) for security and recovery notes.

## More information

- [Configuration and architecture](docs/configuration.md)
- [Operating and tuning the cluster](docs/operations.md)
- [Model configuration and gated models](gitops/vllm/README.md)
- [Contributor instructions](AGENTS.md); commits require `git commit -s`

[MIT License](LICENSE)
