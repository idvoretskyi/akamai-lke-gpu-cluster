# Operations

Commands below start from the repository root unless stated otherwise.

## Check and access the model

Run `scripts/status.sh` and `scripts/chat.sh "Hello"`. For an OpenAI-compatible
client, `scripts/ui.sh model` opens a tunnel directly to the model on
`http://localhost:8080/v1`; use model `coder` and any API key. Stop the tunnel
with Ctrl-C. `scripts/ui.sh argocd`, `grafana` or `prometheus` opens the
corresponding UI and prints a login where applicable.

The Gateway uses host-based routing. To reach it manually:

```bash
kubectl port-forward -n envoy-gateway-system \
  "$(kubectl get svc -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=kserve-ingress-gateway -o name)" 8080:80 &
curl -s http://localhost:8080/v1/chat/completions \
  -H 'Host: coder-vllm.kserve.local' -H 'Content-Type: application/json' \
  -d '{"model":"coder","messages":[{"role":"user","content":"Hello"}]}'
```

Stop the background port-forward when finished. To use the example with
[OpenCode](https://opencode.ai), keep `scripts/ui.sh model` running and launch
OpenCode in another terminal with:

```bash
OPENCODE_CONFIG=/path/to/akamai-lke-gpu-cluster/examples/opencode/opencode.json opencode
```

## Cost and lifecycle

The default GPU node is approximately $0.52/hour; the full cluster is about
$430/month. With the GPU pool removed, the system cluster still incurs charges
(approximately $55/month). Prices are approximate.

```bash
scripts/gpu-down.sh   # remove GPU pool; model remains Pending
scripts/gpu-up.sh     # restore pool, wait for the model
```

These scripts modify `tofu/tofu.auto.tfvars` and run targeted applies. Before
changing anything, `gpu-up.sh` checks that the current Kubernetes context points
to the cluster in OpenTofu state; set `KUBECTL_CONTEXT` to select another
context. Its optional timeout (for example `scripts/gpu-up.sh 5h`) includes the
apply and subsequent waits, but does not interrupt an apply already running.
Restoring the GPU replaces the node and downloads the weights again. To delete the whole
cluster, run `tofu destroy` from `tofu/`; `tofu apply` recreates it. Default
monitoring volumes are deleted. Volumes using `linode-block-storage-retain`
and externally created Object Storage buckets persist and may still be billed.
Check detached volumes before deleting any data:

```bash
linode-cli volumes list --text --format id,label,size,linode_id
```

## GPU scheduling

The model holds the only GPU by default, so `scripts/gpu-test.sh` needs a second
GPU node or the model must first be removed. Scaling the model down is reverted
by KServe and Argo CD. To free the card on a single-GPU cluster, delete the
`vllm` Argo CD Application (its finalizer also deletes the model), run the
test, then restore it with `tofu apply -replace=helm_release.applications` from
`tofu/`; a plain apply does not restore a manually deleted Application. This
interrupts the model. For GPU sharing, HAMi's `deviceSplitCount` and per-pod
`nvidia.com/gpumem` limits must be configured together.

## Performance

Run `scripts/bench.sh` on an otherwise idle model before and after each change.
The default model uses GGUF `UD-Q4_K_XL`, a DFlash2 drafter, 64k context and
8-bit KV cache. The runtime's `--fit` leaves a 512 MiB VRAM reserve and selects
GPU placement; do not set `-ngl`, `-ot`, `--cpu-moe` or `--n-cpu-moe`, which
disable its automatic fit. Check the benchmark output for GPU offload: a model
partly on the CPU can be much slower.

Qwen4 is an alternative; see the [model guide](../gitops/vllm/README.md).
Measurements on 26 Dec 2026 in `de-fra-2` with llama.cpp `b13409` were 69–74
output tokens/s and about 2,950 prompt tokens/s for that model. They do not
measure the current default model. The larger `g2-gpu-rtx4000a1-m` plan offers
32 GB host RAM instead of 16 GB; adjust the pod memory limit if using it for a
model that needs the extra RAM. Changing node type replaces the GPU node.

## Security and recovery

Restrict `allowed_kubectl_ips` to your own IPv4 CIDRs. If locked out, update
the list and use the Linode API via `tofu apply -target=linode_lke_cluster.gpu_cluster`.
The node firewall is separate from the control-plane ACL. Keep the
unauthenticated model Gateway private; do not use `LoadBalancer` without adding
appropriate authentication. Protect state files and kubeconfigs, which contain
credentials. Grafana persists its password in its volume; changing the variable
alone does not reset an existing password. Use Grafana's admin CLI to reset it
when needed.

For changes to both the runtime and model, update the runtime with OpenTofu
before Argo CD syncs the model change. Point `gitops_target_revision` at a
feature branch, apply that branch, then merge and switch the revision back to
`main`. See [configuration](configuration.md) for all settings.
