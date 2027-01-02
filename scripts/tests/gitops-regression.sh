#!/usr/bin/env bash
# Verify unsafe model edits are rejected by the GitOps consistency check.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
kubectl kustomize "$root/gitops/vllm" > "$tmp/original.yaml"

python3 - "$tmp" <<'PY'
import copy
import pathlib
import sys
import yaml

root = pathlib.Path(sys.argv[1])
with (root / 'original.yaml').open() as source:
    original = list(yaml.safe_load_all(source))

def write(name, toleration=None, flag=None):
    docs = copy.deepcopy(original)
    service = next(item for item in docs if item and item['kind'] == 'InferenceService')
    predictor = service['spec']['predictor']
    if toleration is not None:
        predictor['tolerations'] = [toleration]
    if flag is not None:
        predictor['model']['args'].append(flag)
    with (root / f'{name}.yaml').open('w') as destination:
        yaml.safe_dump_all(docs, destination)

base = {'key': 'nvidia.com/gpu', 'effect': 'NoSchedule'}
write('equal-present', {**base, 'operator': 'Equal', 'value': 'present'})
write('default-equal', {**base, 'value': 'present'})
write('wrong-value', {**base, 'operator': 'Equal', 'value': 'other'})
write('missing-value', {**base, 'operator': 'Equal'})
write('exists-with-value', {**base, 'operator': 'Exists', 'value': 'present'})
for name, flag in [('gpu-layers', '--gpu-layers=1'), ('cmoe', '-cmoe'), ('ncmoe', '-ncmoe=1')]:
    write(name, flag=flag)
PY

cat > "$tmp/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == kustomize ]] || exit 1
cat "$MOCK_MANIFEST"
MOCK
chmod +x "$tmp/bin/kubectl"
export PATH="$tmp/bin:$PATH"
for fixture in equal-present default-equal; do
  MOCK_MANIFEST="$tmp/$fixture.yaml" bash "$root/scripts/tests/gitops-check.sh" > /dev/null
done
for fixture in wrong-value missing-value exists-with-value gpu-layers cmoe ncmoe; do
  if MOCK_MANIFEST="$tmp/$fixture.yaml" bash "$root/scripts/tests/gitops-check.sh" > "$tmp/error" 2>&1; then
    echo "unsafe model fixture accepted: $fixture" >&2; exit 1
  fi
  case "$fixture" in
    wrong-value|missing-value|exists-with-value) grep -q 'GPU taint is not tolerated' "$tmp/error" ;;
    *) grep -q 'manual placement disables --fit' "$tmp/error" ;;
  esac
done
echo 'GitOps safety regressions: OK'
