#!/usr/bin/env bash
# Offline tests for the read-only serving CRD preflight.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH" MOCK_DIR="$tmp"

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
[[ "$*" == '--context test-context get crds -o json' ]] || exit 1
owner=kserve-llmisvc
[[ ${MOCK_WRONG_OWNER:-0} == 0 ]] || owner=kserve-crd
printf '{"items":[{"metadata":{"name":"inferencepools.inference.networking.k8s.io","annotations":{"meta.helm.sh/release-name":"%s","meta.helm.sh/release-namespace":"kserve"}}},{"metadata":{"name":"llminferenceservices.serving.kserve.io","annotations":{"meta.helm.sh/release-name":"kserve-llmisvc-crd","meta.helm.sh/release-namespace":"kserve"}}}]}' "$owner"
MOCK
chmod +x "$tmp/bin/helm" "$tmp/bin/kubectl"

bash "$root/scripts/check-serving-crds.sh" test-context > "$tmp/result"
grep -q 'No shared or incorrectly owned CRDs found' "$tmp/result"
for release in kserve-llmisvc kserve-runtime-configs kserve-llmisvc-crd; do
  grep -Fxq -- "--kube-context test-context get manifest $release -n kserve" "$tmp/helm.log"
  grep -Fxq -- "--kube-context test-context get hooks $release -n kserve" "$tmp/helm.log"
done

for scenario in MOCK_OVERLAP MOCK_WRONG_OWNER MOCK_MISSING_CORE; do
  if env "$scenario=1" bash "$root/scripts/check-serving-crds.sh" test-context > /dev/null 2>&1; then
    echo "preflight accepted $scenario" >&2; exit 1
  fi
done
if MOCK_DELETE_HOOK=kserve-llmisvc bash "$root/scripts/check-serving-crds.sh" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a delete hook' >&2; exit 1
fi
if MOCK_MISSING_RELEASE=kserve-runtime-configs bash "$root/scripts/check-serving-crds.sh" test-context > /dev/null 2>&1; then
  echo 'preflight accepted a missing release' >&2; exit 1
fi
echo 'serving CRD preflight: OK'
