#!/usr/bin/env bash
# Check that the local runtime, model and bootstrap Application agree.
# Requires helm, kubectl and Python with PyYAML; no cluster is contacted.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

helm template ci "$root/tofu/charts/kserve-runtimes" -n kserve > "$tmp/runtime.yaml"
helm template ci "$root/tofu/charts/argo-cd-apps" -n argocd \
  -f "$root/tofu/charts/argo-cd-apps/ci/application-values.yaml" > "$tmp/app.yaml"
kubectl kustomize "$root/gitops/vllm" > "$tmp/model.yaml"

python3 - "$tmp" <<'PY'
import pathlib
import re
import sys
import yaml

root = pathlib.Path(sys.argv[1])

def docs(name):
    with (root / name).open() as source:
        return [item for item in yaml.safe_load_all(source) if item]

def one(items, kind):
    matches = [item for item in items if item['kind'] == kind]
    assert len(matches) == 1, f'expected one {kind}, got {len(matches)}'
    return matches[0]

runtime = one(docs('runtime.yaml'), 'ClusterServingRuntime')
container = runtime['spec']['containers'][0]
assert re.search(r':server-cuda-b\d+$', container['image']), 'CUDA image must be pinned'
cache = {item['name']: item['value'] for item in container['env']}
assert cache['HF_HOME'] == cache['LLAMA_CACHE'], 'runtime cache paths differ'

manifests = docs('model.yaml')
service = one(manifests, 'InferenceService')
predictor = service['spec']['predictor']
model = predictor['model']
assert model['runtime'] == runtime['metadata']['name'], 'runtime name mismatch'
assert predictor['deploymentStrategy']['type'] == 'Recreate', 'one GPU requires Recreate'
assert predictor['nodeSelector']['nodepool.lke/role'] == 'gpu', 'model is not pinned to GPU'
assert any(t.get('key') == 'nvidia.com/gpu' and t.get('effect') == 'NoSchedule' and
           ((t.get('operator', 'Equal') == 'Exists' and t.get('value', '') == '') or
            (t.get('operator', 'Equal') == 'Equal' and t.get('value') == 'present'))
           for t in predictor['tolerations']), 'GPU taint is not tolerated'
assert str(model['resources']['limits']['nvidia.com/gpu']) == '1', 'model needs one GPU'
assert str(model['resources']['requests']['nvidia.com/gpu']) == '1', 'model must request one GPU'
mount = next((m for m in model['volumeMounts'] if m['mountPath'] == cache['HF_HOME']), None)
assert mount, 'runtime cache is not mounted'
assert any(v['name'] == mount['name'] and v.get('hostPath', {}).get('path') == '/var/lib/model-cache'
           for v in predictor['volumes']), 'model cache hostPath mismatch'
args = container['args'] + model['args']
assert args[args.index('--alias') + 1] == service['metadata']['name'] == 'coder', 'model alias mismatch'
assert not any(a.split('=', 1)[0] in {
    '-ngl', '--gpu-layers', '--n-gpu-layers', '-ot', '--override-tensor',
    '-cmoe', '--cpu-moe', '-ncmoe', '--n-cpu-moe'
} for a in args), 'manual placement disables --fit'
monitor = one(manifests, 'PodMonitor')
for key, value in monitor['spec']['selector']['matchLabels'].items():
    assert predictor['labels'].get(key) == value, 'PodMonitor selector mismatch'

application = one(docs('app.yaml'), 'Application')
options = application['spec']['syncPolicy']['syncOptions']
assert 'CreateNamespace=true' not in options, 'OpenTofu owns the model namespace'
print('GitOps runtime and model: OK')
PY
