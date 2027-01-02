# Configuration and architecture

Copy `tofu/tofu.auto.tfvars.example` to `tofu/tofu.auto.tfvars` and set the
required values. OpenTofu loads it automatically; the file is git-ignored.
Chart versions, storage sizes and other opinionated defaults live in
`tofu/locals.tf` and `tofu/values/`.

| Setting | Default | Purpose |
|---|---|---|
| `allowed_kubectl_ips` | required | IPv4 CIDRs permitted by the Kubernetes control-plane ACL |
| `grafana_admin_password` | required | At least 12 characters; stored in OpenTofu state |
| `region` | `de-fra-2` | Choose a region that offers the GPU plan |
| `kubernetes_version` | `1.36` | LKE retires old versions; update as needed |
| `gpu_node_type`, `gpu_node_count` | RTX 4000 Ada small, 1 | Each model pod takes one whole GPU |
| `gpu_enabled` | `true` | `false` removes the GPU pool and leaves the model Pending |
| `system_node_type` | `g6-standard-4` | Hosts the platform; must differ from `gpu_node_type` |
| `gateway_service_type` | `ClusterIP` | `LoadBalancer` exposes an unauthenticated model publicly |
| `gitops_repo_url`, `gitops_target_revision` | this repo, `main` | Git source Argo CD syncs |
| `model_s3_access_key`, `model_s3_secret_key` | empty | Optional credentials for an [Object Storage mirror](object-storage.md) |
| `monitoring_storage_class` | `linode-block-storage` | Keep the existing class when upgrading; PVC storage classes are immutable |
| `merge_kubeconfig` | `true` | Merge the LKE kubeconfig into `~/.kube/config` |
| `cluster_name_prefix` | system username | Prefix of the LKE cluster label |

**Existing monitoring PVCs:** If they use `linode-block-storage-retain`, keep
that setting for an in-place upgrade even if retention is no longer desired.
PVC storage classes cannot be changed in place. To use the new default, back
up any data you need and recreate the cluster; retained volumes persist and
continue billing until separately removed.

OpenTofu `check` blocks issue warnings, not errors, for a GPU plan not known in
the region, a disabled GPU pool, a public Gateway or an API ACL containing
`0.0.0.0/0`.

## How the pieces fit

OpenTofu creates the LKE cluster, fixed-size system and GPU pools, node
firewall, platform Helm releases, and the Argo CD Application. Argo CD syncs
`gitops/vllm/`, which defines the model `InferenceService` and its metrics.
KServe Standard mode creates ordinary Kubernetes workloads and an HTTPRoute;
Envoy Gateway routes requests using the host `coder-vllm.kserve.local`.

The platform runs on `nodepool.lke/role=system`. GPU nodes have
`nodepool.lke/role=gpu` and a `nvidia.com/gpu=present:NoSchedule` taint. GPU
workloads need the corresponding selector and toleration, and a GPU resource
limit. LKE supplies the NVIDIA driver and runtime; HAMi supplies the device
plugin, scheduler and GPU metrics. The default configuration gives the model
the whole card and uses a `Recreate` deployment strategy.

The model's GGUF files are cached in `/var/lib/model-cache` on the GPU node.
The cache survives a pod restart but disappears when the node is replaced. The
Kubernetes API ACL protects the control plane; the Cloud Firewall protects the
nodes. The Gateway defaults to ClusterIP and has no authentication.

## Repository map

- `tofu/`: cluster, platform releases, chart values, local charts and example variables.
- `gitops/vllm/`: Argo CD's model workload.
- `scripts/`: operational commands using `kubectl`, `curl` and `jq`.
- `examples/`: client configuration.
- `AGENTS.md`: development checks and non-obvious constraints.
