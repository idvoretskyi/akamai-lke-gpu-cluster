#!/usr/bin/env bash
# Remove the GPU pool to stop paying for the GPU (~$0.52/hr). The cluster and
# platform stay up; the model stays Pending until scripts/gpu-up.sh.
#
# Usage: scripts/gpu-down.sh
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$(dirname "${BASH_SOURCE[0]}")/../tofu"
set_gpu_enabled false
# Targeted: only the pool changes, and this skips fetching every Helm chart.
tofu apply -auto-approve -target=linode_lke_cluster.gpu_cluster
