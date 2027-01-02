#!/usr/bin/env bash
# Check cluster health. Each failed or unavailable check makes the exit non-zero.
# Usage: scripts/status.sh
set -euo pipefail

echo "context: $(kubectl config current-context)"
echo
fail=0
check() { # check <name> <json-or-empty> <jq-filter>
  local name="$1" json="$2" filter="$3" result count bad
  if [[ -z "$json" ]] || ! result=$(jq -er "$filter" <<<"$json"); then
    echo "FAIL  $name: unreachable or invalid response"
    fail=1
    return
  fi
  count=$(jq -r '.count' <<<"$result")
  bad=$(jq -r '.bad | join(" ")' <<<"$result")
  if [[ "$count" -gt 0 && -z "$bad" ]]; then
    echo "PASS  $name ($count)"
  else
    echo "FAIL  $name ($count): ${bad:-none found}"
    fail=1
  fi
}
get() { kubectl get "$@" -o json 2>/dev/null || true; }

# Read each resource once, so the count and failures describe the same snapshot.
check 'nodes Ready' "$(get nodes)" '
  {count: (.items | length), bad: [.items[] |
    select(([.status.conditions[]? | select(.type == "Ready")][0].status) != "True") | .metadata.name]}'
check 'pods Running and Ready' "$(get pods -A)" '
  {count: (.items | length), bad: [.items[] | select(.status.phase != "Succeeded") |
    select(.status.phase != "Running" or
      ([.status.conditions[]? | select(.type == "Ready")][0].status) != "True") |
    "\(.metadata.namespace)/\(.metadata.name) (\(.status.phase))"]}'
check 'model InferenceService Ready' "$(get inferenceservice -A)" '
  {count: (.items | length), bad: [.items[] |
    select(([.status.conditions[]? | select(.type == "Ready")][0].status) != "True") |
    "\(.metadata.namespace)/\(.metadata.name)"]}'
check 'Argo CD applications Synced and Healthy' "$(get applications -n argocd)" '
  {count: (.items | length), bad: [.items[] |
    select(.status.sync.status != "Synced" or .status.health.status != "Healthy") |
    "\(.metadata.name) (\(.status.sync.status)/\(.status.health.status))"]}'
check 'Gateway Programmed' "$(get gateway -n kserve)" '
  {count: (.items | length), bad: [.items[] |
    select(([.status.conditions[]? | select(.type == "Programmed")][0].status) != "True") | .metadata.name]}'

echo
if [[ "$fail" -eq 0 ]]; then echo 'all healthy'; else echo 'something is wrong'; fi
exit "$fail"
