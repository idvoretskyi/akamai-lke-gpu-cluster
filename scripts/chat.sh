#!/usr/bin/env bash
# Ask the model a question. Opens a temporary port-forward to the private
# Envoy Gateway, sends one OpenAI-style chat request, prints the reply, and
# closes the port-forward again.
#
# Usage:   scripts/chat.sh "Why is the sky blue?"
#          scripts/chat.sh                      # uses a default question
# Env:     MODEL=coder  NAMESPACE=vllm  MAX_TOKENS=512
set -euo pipefail

PROMPT="${1:-Explain in two sentences what KServe does.}"
MODEL="${MODEL:-coder}"
NAMESPACE="${NAMESPACE:-vllm}"
MAX_TOKENS="${MAX_TOKENS:-512}"
GATEWAY_NS=envoy-gateway-system
GATEWAY=kserve-ingress-gateway

svc=$(kubectl get svc -n "$GATEWAY_NS" \
  -l "gateway.envoyproxy.io/owning-gateway-name=$GATEWAY" -o name | head -n1)
if [ -z "$svc" ]; then
  echo "No Envoy service for gateway '$GATEWAY' in $GATEWAY_NS. Is the cluster up? (scripts/status.sh)" >&2
  exit 1
fi

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_port_forward "$GATEWAY_NS" "$svc" 80

# The prompt travels through the environment into jq, never through the shell.
PROMPT="$PROMPT" jq -n --arg m "$MODEL" --argjson n "$MAX_TOKENS" \
  '{model: $m, max_tokens: $n, messages: [{role: "user", content: env.PROMPT}]}' |
  curl -sS --fail-with-body "http://127.0.0.1:$port/v1/chat/completions" \
    -H "Host: $MODEL-$NAMESPACE.kserve.local" \
    -H 'Content-Type: application/json' -d @- |
  jq -r '.choices[0].message.content, "-- tokens: \(.usage.prompt_tokens) in / \(.usage.completion_tokens) out"'
