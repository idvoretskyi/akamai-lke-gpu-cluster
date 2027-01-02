#!/usr/bin/env bash
# Offline regression tests for shared script helpers. No cluster is needed.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

(
  cd "$tmp"
  set_gpu_enabled false
  grep -qx 'gpu_enabled = false' tofu.auto.tfvars
  printf 'gpu_enabled = false # keep this comment\n' > tofu.auto.tfvars
  set_gpu_enabled true
  grep -qx 'gpu_enabled = true # keep this comment' tofu.auto.tfvars
  set_gpu_enabled false
  grep -qx 'gpu_enabled = false # keep this comment' tofu.auto.tfvars
)

# A successful port-forward must use the port printed by kubectl and clean up.
(
  kubectl() {
    echo 'Forwarding from 127.0.0.1:23456 -> 8080'
    exec sleep 60
  }
  start_port_forward example deploy/example 8080
  [[ "$port" == 23456 ]]
  printf '%s\n%s\n' "$port_forward_pid" "$port_forward_log" > "$tmp/forward"
)
mapfile -t forward < "$tmp/forward"
if kill -0 "${forward[0]}" 2>/dev/null || [[ -e "${forward[1]}" ]]; then
  echo 'port-forward process or log was not cleaned up' >&2
  exit 1
fi

# A failed kubectl must report failure, not return a port from another process.
if (
  kubectl() { echo 'simulated failure' >&2; return 1; }
  start_port_forward example deploy/example 8080
) 2>"$tmp/error"; then
  echo 'port-forward failure went undetected' >&2
  exit 1
fi
grep -q 'simulated failure' "$tmp/error"
echo 'shared script helpers: OK'
