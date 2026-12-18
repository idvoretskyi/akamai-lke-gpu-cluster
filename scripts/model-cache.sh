#!/usr/bin/env bash
# See what is on the model volume, and free space before or after switching
# models. Uses a small temporary pod, so it also works when the model pod can't
# start because the volume is full. Needs the GPU node, where the volume is
# attached, but not the GPU.
#
# Usage:   scripts/model-cache.sh                        # list models and free space
#          scripts/model-cache.sh rm models--org--name   # delete one downloaded model
# Env:     NAMESPACE=vllm
set -euo pipefail

NAMESPACE="${NAMESPACE:-vllm}"
IMAGE=busybox:1.37

# $1: model directory to delete, or empty
# shellcheck disable=SC2016 # expands inside the pod
script='set -e
cd /cache
if [ -n "$1" ]; then
  found=$(find . -maxdepth 2 -type d -name "$1")
  [ -n "$found" ] || { echo "not found: $1"; exit 1; }
  rm -rf "$found"
  echo "deleted $1"
fi
echo "models:"
find . -maxdepth 2 -type d -name "models--*" -exec du -sh {} \;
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

overrides=$(jq -n --arg image "$IMAGE" --arg script "$script" --arg name "$name" '{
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
}')

kubectl run "model-cache-$RANDOM" -n "$NAMESPACE" --image="$IMAGE" --restart=Never \
  --rm --attach --quiet --pod-running-timeout=3m --overrides="$overrides"
