#!/usr/bin/env bash
# See what is on the model volume, and free space before or after switching
# models. Uses a small temporary pod, so it also works when the model pod can't
# start because the volume is full. Needs the GPU node, where the volume is
# attached, but not the GPU. Don't delete a model that is being downloaded.
#
# Usage:   scripts/model-cache.sh                        # list models and free space
#          scripts/model-cache.sh rm models--org--name   # delete one downloaded model
# Env:     NAMESPACE=vllm
set -euo pipefail

NAMESPACE="${NAMESPACE:-vllm}"
IMAGE=busybox:1.37

# $1: model directory to delete, or empty
# The runtime sets LLAMA_CACHE to the volume's cache directory, so models and
# .locks sit at its root, not under hub/ as with HF_HOME alone.
# shellcheck disable=SC2016 # expands inside the pod
script='set -e
cd /cache
if [ -n "$1" ]; then
  [ -d "$1" ] || { echo "not found: $1"; exit 1; }
  rm -rf "$1" ".locks/$1"
  echo "deleted $1"
fi
echo "models:"
for d in models--*; do [ ! -d "$d" ] || du -sh "$d"; done
echo "volume:"
df -h /cache'

name=
case "${1:-}" in
  "") ;;
  rm)
    name="${2:-}"
    if ! [[ "$name" =~ ^models--[A-Za-z0-9._-]+$ ]]; then
      echo "usage: $0 rm models--org--name (run $0 to list them)" >&2
      exit 2
    fi
    ;;
  *)
    echo "usage: $0 [rm models--org--name]" >&2
    exit 2
    ;;
esac

# The volume attaches to one node at a time: use the node of the pod that has it,
# else any GPU node.
node=$(kubectl get pods -n "$NAMESPACE" -o json | jq -r '[.items[]
  | select(.status.phase == "Running" or .status.phase == "Pending")
  | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == "model-cache"))
  | .spec.nodeName // empty] | first // empty')

overrides=$(jq -n --arg node "$node" --arg image "$IMAGE" --arg script "$script" --arg name "$name" '{
  spec: {
    nodeSelector: {"nodepool.lke/role": "gpu"},
    tolerations: [{key: "nvidia.com/gpu", operator: "Exists", effect: "NoSchedule"}],
    containers: [{
      name: "model-cache", image: $image,
      command: ["sh", "-c", $script, "sh", $name],
      volumeMounts: [{name: "cache", mountPath: "/cache", subPath: "huggingface"}]
    }],
    volumes: [{name: "cache", persistentVolumeClaim: {claimName: "model-cache"}}]
  }
} | if $node != "" then .spec.nodeName = $node else . end')

kubectl run "model-cache-$RANDOM" -n "$NAMESPACE" --image="$IMAGE" --restart=Never \
  --rm --attach --quiet --pod-running-timeout=3m --overrides="$overrides"
