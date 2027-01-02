#!/usr/bin/env bash
# Offline tests: all tofu and kubectl calls below are fakes, not a live cluster.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project/scripts" "$tmp/project/tofu" "$tmp/bin"
cp "$root/scripts/"{gpu-up.sh,gpu-test.sh,status.sh,lib.sh} "$tmp/project/scripts/"
export MOCK_DIR="$tmp" PATH="$tmp/bin:$PATH"

cat > "$tmp/bin/tofu" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'tofu %s\n' "$*" >> "$MOCK_DIR/log"
case "$1" in
  show)
    printf '{"values":{"root_module":{"resources":[{"address":"linode_lke_cluster.gpu_cluster","values":{"kubeconfig":"ZHVtbXk="}}]}}}' ;;
  apply) [[ ${MOCK_APPLY_DELAY:-0} == 0 ]] || /bin/sleep "$MOCK_APPLY_DELAY" ;;
  *) exit 1 ;;
esac
MOCK
cat > "$tmp/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "$MOCK_DIR/log"
if [[ ${1:-} == --context ]]; then shift 2; fi
case "$1 $2" in
  'config current-context') echo chosen ;;
  'config view')
    if [[ "$*" == *--kubeconfig=/dev/stdin* ]]; then
      cat >/dev/null; echo https://expected.example
    elif [[ ${MOCK_MISMATCH:-0} == 1 ]]; then echo https://other.example
    else echo https://expected.example; fi ;;
  'get pods')
    if [[ ${MOCK_STATUS:-0} == 1 ]]; then
      printf '{"items":[{"metadata":{"namespace":"vllm","name":"coder"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"%s"}]}}]}' "${MOCK_POD_READY:-True}"
    else echo pod/coder-predictor-1; fi ;;
  'get nodes')
    if [[ ${MOCK_STATUS:-0} == 1 ]]; then
      echo '{"items":[{"metadata":{"name":"node"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}'
    else echo 1; fi ;;
  'get inferenceservice') echo '{"items":[{"metadata":{"namespace":"vllm","name":"coder"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}' ;;
  'get applications') echo '{"items":[{"metadata":{"name":"vllm"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}}]}' ;;
  'get gateway') echo '{"items":[{"metadata":{"name":"gateway"},"status":{"conditions":[{"type":"Programmed","status":"True"}]}}]}' ;;
  'create -f') cat >/dev/null; [[ ${MOCK_CREATE_FAIL:-0} == 0 ]] || exit 1; echo pod/gpu-test-abc ;;
  delete*|wait*|logs*|describe*) : ;;
  *) exit 1 ;;
esac
MOCK
cat > "$tmp/bin/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$tmp/bin/"*

absent() {
  if grep -Fq -- "$1" "$tmp/log"; then
    echo "unexpected command: $1" >&2
    return 1
  fi
}

vars="$tmp/project/tofu/tofu.auto.tfvars"
printf 'gpu_enabled = false\n' > "$vars"
: > "$tmp/log"
if bash "$tmp/project/scripts/gpu-up.sh" 1.5h > /dev/null 2>&1; then
  echo 'invalid timeout accepted' >&2; exit 1
fi
grep -qx 'gpu_enabled = false' "$vars"
[[ ! -s "$tmp/log" ]]
if MOCK_MISMATCH=1 bash "$tmp/project/scripts/gpu-up.sh" 10s > /dev/null 2>&1; then
  echo 'mismatched context accepted' >&2; exit 1
fi
grep -qx 'gpu_enabled = false' "$vars"
absent 'tofu apply'

: > "$tmp/log"
KUBECTL_CONTEXT=custom bash "$tmp/project/scripts/gpu-up.sh" 10s > /dev/null
grep -qx 'gpu_enabled = true' "$vars"
grep -q '^tofu apply' "$tmp/log"
grep -Fq 'kubectl --context custom get pods' "$tmp/log"
grep -Fq 'delete pod -n vllm -l app.kubernetes.io/name=coder --field-selector=status.phase=Pending,spec.nodeName=' "$tmp/log"
grep -Fq 'wait pod -n vllm -l app.kubernetes.io/name=coder' "$tmp/log"
absent '--all'

: > "$tmp/log"
if MOCK_APPLY_DELAY=2 bash "$tmp/project/scripts/gpu-up.sh" 1s > /dev/null 2>&1; then
  echo 'expired startup deadline accepted' >&2; exit 1
fi
absent 'kubectl --context chosen delete'

: > "$tmp/log"
bash "$tmp/project/scripts/gpu-test.sh" > /dev/null
grep -Fxq 'kubectl delete pod/gpu-test-abc --ignore-not-found --wait=false' "$tmp/log"
absent 'kubectl delete pod gpu-test --ignore-not-found'
: > "$tmp/log"
if MOCK_CREATE_FAIL=1 bash "$tmp/project/scripts/gpu-test.sh" > /dev/null 2>&1; then
  echo 'failed GPU test creation accepted' >&2; exit 1
fi
absent 'kubectl delete'

: > "$tmp/log"
MOCK_STATUS=1 bash "$tmp/project/scripts/status.sh" > /dev/null
for resource in nodes pods inferenceservice applications gateway; do
  [[ $(grep -c "^kubectl get $resource" "$tmp/log") == 1 ]]
done
if MOCK_STATUS=1 MOCK_POD_READY=False bash "$tmp/project/scripts/status.sh" > /dev/null; then
  echo 'unready pod was reported healthy' >&2; exit 1
fi
echo 'operational scripts: OK'
