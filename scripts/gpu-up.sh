#!/usr/bin/env bash
# Restore the GPU pool and wait for the model. The deadline includes apply,
# but an apply already in progress is not interrupted when the deadline expires.
# Usage: KUBECTL_CONTEXT=<context> scripts/gpu-up.sh [timeout, default 4h]
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$(dirname "${BASH_SOURCE[0]}")/../tofu"

timeout="${1:-4h}"
if [[ ! "$timeout" =~ ^([0-9]+)([hms]?)$ ]]; then
  echo "Timeout must be a positive number of seconds, or use s, m or h (e.g. 4h)." >&2
  exit 2
fi
seconds=$((10#${BASH_REMATCH[1]}))
case "${BASH_REMATCH[2]}" in
  h) seconds=$((seconds * 3600)) ;;
  m) seconds=$((seconds * 60)) ;;
esac
if (( seconds <= 0 )); then echo "Timeout must be greater than zero." >&2; exit 2; fi
deadline=$(( $(date +%s) + seconds ))

# An externally managed kubeconfig may name this cluster differently from the
# auto-merged context. Compare API servers before changing the tfvars or pool.
kubectl_context="${KUBECTL_CONTEXT:-$(kubectl config current-context)}"
state_server=$(tofu show -json | jq -er '
  .values.root_module.resources[] | select(.address == "linode_lke_cluster.gpu_cluster") | .values.kubeconfig' |
  base64 -d | kubectl config view --kubeconfig=/dev/stdin -o jsonpath='{.clusters[0].cluster.server}')
context_server=$(kubectl config view --context "$kubectl_context" --minify -o jsonpath='{.clusters[0].cluster.server}')
if [[ -z "$state_server" || "$context_server" != "$state_server" ]]; then
  echo "Kubernetes context '$kubectl_context' does not match the cluster in OpenTofu state." >&2
  echo "Select the correct context or set KUBECTL_CONTEXT, then retry." >&2
  exit 1
fi
k() { kubectl --context "$kubectl_context" "$@"; }

set_gpu_enabled true
# Do not interrupt an in-progress apply: it needs to leave state consistent.
tofu apply -auto-approve \
  -target=linode_lke_cluster.gpu_cluster \
  -target=linode_firewall.lke_firewall

remaining() {
  local seconds_left=$((deadline - $(date +%s)))
  (( seconds_left > 0 )) || return 1
  printf '%ss' "$seconds_left"
}
wait_for() { # wait_for <description> <command> [args...]
  local what="$1" left; shift
  until "$@" >/dev/null 2>&1; do
    left=$(remaining) || { echo "Timed out waiting for $what." >&2; return 1; }
    left=${left%s}
    (( left > 5 )) && left=5
    sleep "$left"
  done
}
has_pods() {
  local left
  left=$(remaining) || return 1
  [[ -n "$(k get pods -n vllm -l app.kubernetes.io/name=coder --request-timeout="$left" -o name)" ]]
}
gpu_advertised() {
  local left gpus
  left=$(remaining) || return 1
  gpus=$(k get nodes -l nodepool.lke/role=gpu --request-timeout="$left" \
    -o jsonpath='{.items[*].status.allocatable.nvidia\.com/gpu}') || return 1
  grep -q '[1-9]' <<<"$gpus"
}

# KServe's Ready condition can stay True while the model pod is Pending.
wait_for "the model pod" has_pods
wait_for "the GPU to be advertised" gpu_advertised
left=$(remaining) || { echo "Timed out waiting for the GPU." >&2; exit 1; }
left=${left%s}
(( left > 15 )) && left=15
sleep "$left"
left=$(remaining) || { echo "Timed out waiting for the model." >&2; exit 1; }
# HAMi backs off after a scheduling rejection; only recreate unscheduled model pods.
k delete pod -n vllm -l app.kubernetes.io/name=coder \
  --field-selector=status.phase=Pending,spec.nodeName= --ignore-not-found \
  --wait=true --timeout="$left" --request-timeout="$left"
wait_for "the replacement model pod" has_pods
left=$(remaining) || { echo "Timed out waiting for the model." >&2; exit 1; }
k wait pod -n vllm -l app.kubernetes.io/name=coder \
  --for=condition=Ready --timeout="$left" --request-timeout="$left"
