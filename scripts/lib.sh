#!/usr/bin/env bash
# Shared helpers for the short operational scripts. Source, do not execute.

# Start a port-forward on a free local port, and clean it up when the caller exits.
# Sets `port`; uses kubectl's output rather than probing a possibly unrelated service.
start_port_forward() { # start_port_forward <namespace> <resource> <remote-port>
  port_forward_log=$(mktemp)
  kubectl port-forward -n "$1" "$2" ":$3" >"$port_forward_log" 2>&1 &
  port_forward_pid=$!
  trap 'kill "$port_forward_pid" 2>/dev/null || true; wait "$port_forward_pid" 2>/dev/null || true; rm -f "$port_forward_log"' EXIT

  port=
  for _ in {1..60}; do
    if ! kill -0 "$port_forward_pid" 2>/dev/null; then
      echo "port-forward failed:" >&2
      cat "$port_forward_log" >&2
      return 1
    fi
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> .*/\1/p' "$port_forward_log" | head -n1)
    [ -n "$port" ] && return 0
    sleep 0.5
  done
  echo "port-forward did not become ready:" >&2
  cat "$port_forward_log" >&2
  return 1
}

# Persist the GPU pool setting in the automatically loaded configuration.
set_gpu_enabled() { # set_gpu_enabled <true|false>; run from tofu/
  local value="$1" vars_file=tofu.auto.tfvars
  if [[ -f "$vars_file" ]] && grep -qE '^[[:space:]]*gpu_enabled[[:space:]]*=' "$vars_file"; then
    sed -i -E "s/^([[:space:]]*gpu_enabled[[:space:]]*=[[:space:]]*)[^#\/]*([[:space:]]+(#.*|\/\/.*))?$/\\1${value}\\2/" "$vars_file"
  else
    printf '\ngpu_enabled = %s\n' "$value" >> "$vars_file"
  fi
}
