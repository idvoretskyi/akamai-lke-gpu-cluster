#!/usr/bin/env bash
# Raw GPU smoke test: run nvidia-smi in a bare CUDA pod, print the output and
# clean up. The pod needs a whole GPU, so it is rejected (and this script
# fails after 2 minutes) while the model server holds the only one.
#
# docs/operations.md explains how to free the GPU on a one-GPU cluster (scaling
# the model down does not work; KServe and Argo CD put it back). Or add a second
# GPU node (gpu_node_count = 2).
#
# Usage: scripts/gpu-test.sh
set -euo pipefail

# Let Kubernetes choose a unique name; never delete someone else's test pod.
POD=$(kubectl create -f - -o name <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  generateName: gpu-test-
spec:
  restartPolicy: Never
  nodeSelector:
    nodepool.lke/role: gpu
  tolerations:
    - key: nvidia.com/gpu
      operator: Exists
      effect: NoSchedule
  containers:
    - name: cuda
      image: nvidia/cuda:13.0.2-base-ubuntu24.04
      command: ["nvidia-smi"]
      resources:
        limits:
          nvidia.com/gpu: "1"
YAML
)
trap 'kubectl delete "$POD" --ignore-not-found --wait=false >/dev/null' EXIT

if ! kubectl wait "$POD" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s; then
  echo >&2
  echo "The pod did not finish. If it was rejected or is Pending, the GPU is probably taken by the model:" >&2
  kubectl describe "$POD" | sed -n '/^Events:/,$p' >&2
  exit 1
fi
kubectl logs "$POD"
