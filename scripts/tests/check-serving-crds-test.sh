#!/usr/bin/env bash
# Offline tests for the read-only serving CRD preflight.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/project/scripts" "$tmp/project/tofu"
cp "$root/scripts/check-serving-crds.sh" "$tmp/project/scripts/"
preflight="$tmp/project/scripts/check-serving-crds.sh"
export PATH="$tmp/bin:$PATH" MOCK_DIR="$tmp"

cat > "$tmp/bin/tofu" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == 'show -json' ]] || exit 1
printf '{"values":{"root_module":{"resources":[{"address":"linode_lke_cluster.gpu_cluster","values":{"kubeconfig":"ZHVtbXk="}}]}}}'
MOCK
cat > "$tmp/bin/helm" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_DIR/helm.log"
section=$4 release=$5
[[ ${MOCK_MISSING_RELEASE:-} != "$release" ]] || exit 1
if [[ "$section" == hooks ]]; then
  if [[ ${MOCK_DELETE_HOOK:-} == "$release" ]]; then
    printf 'kind: Job\nmetadata:\n  annotations:\n    helm.sh/hook: pre-delete\n'
  fi
  exit 0
fi
case "$release" in
  kserve-crd)
    [[ ${MOCK_MISSING_CORE:-0} == 0 ]] || { printf 'kind: ConfigMap\nmetadata: {name: missing}\n'; exit; }
    for name in clusterstoragecontainers clusterservingruntimes inferenceservices servingruntimes; do
      printf '%s\n' '---' 'kind: CustomResourceDefinition' "metadata: {name: $name.serving.kserve.io}"
    done ;;
  kserve) printf 'kind: ConfigMap\nmetadata: {name: kserve}\n' ;;
  kserve-llmisvc)
    printf 'kind: CustomResourceDefinition\nmetadata: {name: inferencepools.inference.networking.k8s.io}\n'
    if [[ ${MOCK_OVERLAP:-0} == 1 ]]; then
      printf '%s\n' '---' 'kind: List' 'items:' '  - kind: CustomResourceDefinition' '    metadata: {name: clusterstoragecontainers.serving.kserve.io}'
    fi ;;
  kserve-runtime-configs) printf 'kind: LLMInferenceServiceConfig\nmetadata: {name: test}\n' ;;
  kserve-llmisvc-crd)
    printf 'kind: CustomResourceDefinition\nmetadata: {name: llminferenceservices.serving.kserve.io}\n' ;;
  *) exit 1 ;;
esac
MOCK
cat > "$tmp/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'config view --kubeconfig=/dev/stdin '*) cat > /dev/null; echo https://expected.example; exit ;;
  'config view --context test-context --minify '*)
    if [[ ${MOCK_MISMATCH:-0} == 1 ]]; then echo https://other.example; else echo https://expected.example; fi
    exit ;;
  '--context test-context get crds -o json') ;;
  *) exit 1 ;;
esac
owner=kserve-llmisvc
[[ ${MOCK_WRONG_OWNER:-0} == 0 ]] || owner=kserve-crd
core_owner=kserve-crd core_namespace=kserve
[[ ${MOCK_WRONG_CORE_OWNER:-0} == 0 ]] || core_owner=kserve-llmisvc-crd
[[ ${MOCK_WRONG_CORE_NAMESPACE:-0} == 0 ]] || core_namespace=other
printf '{"items":[{"metadata":{"name":"inferencepools.inference.networking.k8s.io","annotations":{"meta.helm.sh/release-name":"%s","meta.helm.sh/release-namespace":"kserve"}}},{"metadata":{"name":"llminferenceservices.serving.kserve.io","annotations":{"meta.helm.sh/release-name":"kserve-llmisvc-crd","meta.helm.sh/release-namespace":"kserve"}}},{"metadata":{"name":"clusterstoragecontainers.serving.kserve.io","annotations":{"meta.helm.sh/release-name":"%s","meta.helm.sh/release-namespace":"%s"}}}]}' "$owner" "$core_owner" "$core_namespace"
MOCK
chmod +x "$tmp/bin/tofu" "$tmp/bin/helm" "$tmp/bin/kubectl"

bash "$preflight" test-context > "$tmp/result"
grep -q 'No shared or incorrectly owned CRDs found' "$tmp/result"
for release in kserve-llmisvc kserve-runtime-configs kserve-llmisvc-crd; do
  grep -Fxq -- "--kube-context test-context get manifest $release -n kserve" "$tmp/helm.log"
  grep -Fxq -- "--kube-context test-context get hooks $release -n kserve" "$tmp/helm.log"
done

for scenario in MOCK_OVERLAP MOCK_WRONG_OWNER MOCK_WRONG_CORE_OWNER MOCK_WRONG_CORE_NAMESPACE MOCK_MISSING_CORE; do
  if env "$scenario=1" bash "$preflight" test-context > /dev/null 2>&1; then
    echo "preflight accepted $scenario" >&2; exit 1
  fi
done
: > "$tmp/helm.log"
if MOCK_MISMATCH=1 bash "$preflight" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a mismatched Kubernetes context' >&2; exit 1
fi
[[ ! -s "$tmp/helm.log" ]]
mv "$tmp/project/tofu" "$tmp/project/tofu-moved"
if bash "$preflight" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a missing OpenTofu directory' >&2; exit 1
fi
[[ ! -s "$tmp/helm.log" ]]
mv "$tmp/project/tofu-moved" "$tmp/project/tofu"
if MOCK_DELETE_HOOK=kserve-llmisvc bash "$preflight" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a delete hook' >&2; exit 1
fi
if MOCK_MISSING_RELEASE=kserve-runtime-configs bash "$preflight" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a missing release' >&2; exit 1
fi
echo 'serving CRD preflight: OK'
