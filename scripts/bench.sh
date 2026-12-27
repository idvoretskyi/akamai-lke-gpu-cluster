#!/usr/bin/env bash
# Measure the model on the live cluster: decode speed, prompt speed at two
# sizes, vRAM and host memory. Numbers come from llama-server's own timings.
# One request at a time; run it on an otherwise idle model.
#
# Usage:   scripts/bench.sh
# Env:     MODEL=qwen4-35b-a3b  NAMESPACE=vllm
set -euo pipefail

MODEL="${MODEL:-qwen4-35b-a3b}"
NAMESPACE="${NAMESPACE:-vllm}"
DEPLOY="deploy/$MODEL-predictor"

log=$(mktemp)
kubectl port-forward -n "$NAMESPACE" "$DEPLOY" :8080 >"$log" 2>&1 &
pf=$!
trap 'kill "$pf" 2>/dev/null || true; rm -f "$log"' EXIT

port=
for _ in $(seq 1 60); do
  if ! kill -0 "$pf" 2>/dev/null; then
    echo "port-forward failed:" >&2
    cat "$log" >&2
    exit 1
  fi
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> .*/\1/p' "$log" | head -n1)
  [ -n "$port" ] && break
  sleep 0.5
done
[ -n "$port" ] || { echo "port-forward did not become ready" >&2; exit 1; }

# Pseudo-code filler, different on every run and line, so nothing is cached.
filler() { # filler <lines>
  awk -v n="$1" -v s="$RANDOM" 'BEGIN { srand(s); for (i = 1; i <= n; i++)
    printf "def step_%d_%d(x):\n    return x * %d + %d\n", i, s, rand() * 1e6, rand() * 1e6 }'
}

run() { # run <label> <max tokens>; prompt on stdin
  jq -Rs --arg m "$MODEL" --argjson n "$2" \
    '{model: $m, max_tokens: $n, cache_prompt: false, messages: [{role: "user", content: .}]}' |
    curl -sS --fail-with-body --max-time 1800 "http://127.0.0.1:$port/v1/chat/completions" \
      -H 'Content-Type: application/json' -d @- |
    jq -r --arg l "$1" '.timings | [$l, .prompt_n, (.prompt_per_second | round), .predicted_n,
      (.predicted_per_second * 10 | round / 10)] | @tsv'
}

{
  printf 'test\tprompt tokens\tprompt tok/s\toutput tokens\toutput tok/s\n'
  echo "Write a Python class for an LRU cache with type hints, docstrings and tests." | run "code" 600
  { filler 250; echo "Summarise this file in one sentence."; } | run "medium prompt" 200
  { filler 1200; echo "Summarise this file in one sentence."; } | run "long prompt" 200
} | awk -F '\t' '{ printf "%-15s %15s %15s %15s %15s\n", $1, $2, $3, $4, $5 }'

echo
echo "vRAM:"
kubectl exec -n "$NAMESPACE" "$DEPLOY" -- nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader
echo "host memory of the pod (total counts towards its limit; file is page cache, mostly weights):"
# shellcheck disable=SC2016 # expands inside the container
kubectl exec -n "$NAMESPACE" "$DEPLOY" -- sh -c '
  cd /sys/fs/cgroup && echo "total $(cat memory.current) limit $(cat memory.max)" && grep -E "^(anon|file) " memory.stat' |
  awk '/^total/ { printf "total %.1f GiB of %.1f GiB\n", $2 / 2^30, $4 / 2^30; next }
       { printf "%s %.1f GiB\n", $1, $2 / 2^30 }'
echo
echo "How much of the model is on the GPU:"
kubectl logs -n "$NAMESPACE" "$DEPLOY" | grep -iE 'model buffer size|offloaded .* layers|failed to fit' || true
