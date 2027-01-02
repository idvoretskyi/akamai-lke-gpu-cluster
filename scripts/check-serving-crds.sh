#!/usr/bin/env bash
# Read-only preflight for docs/remove-unused-serving.md.
# Usage: scripts/check-serving-crds.sh <kubectl-context>
set -euo pipefail

if [[ $# != 1 || -z "$1" ]]; then
  echo "Usage: $0 <kubectl-context>" >&2
  exit 2
fi
context="$1"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Refuse to inspect one cluster and then apply or destroy a different one.
# Only the server URL leaves this pipeline; the state kubeconfig contains secrets.
if ! state_server=$(
  cd "$root/tofu" || exit 1
  tofu show -json | jq -er '
    .values.root_module.resources[] | select(.address == "linode_lke_cluster.gpu_cluster") | .values.kubeconfig' |
    base64 -d | kubectl config view --kubeconfig=/dev/stdin -o jsonpath='{.clusters[0].cluster.server}'
); then
  echo 'Cannot read the cluster server from OpenTofu state; initialize tofu/ and check access.' >&2
  exit 1
fi
if ! context_server=$(kubectl config view --context "$context" --minify -o jsonpath='{.clusters[0].cluster.server}'); then
  echo "Cannot read Kubernetes context '$context'." >&2
  exit 1
fi
if [[ -z "$state_server" || "$context_server" != "$state_server" ]]; then
  echo "Kubernetes context '$context' does not match the cluster in OpenTofu state." >&2
  exit 1
fi

python3 - "$context" <<'PY'
import json
import subprocess
import sys

try:
    import yaml
except ImportError:
    sys.exit('Install Python 3 and PyYAML before running this check.')

context = sys.argv[1]
retired = ('kserve-llmisvc', 'kserve-runtime-configs', 'kserve-llmisvc-crd')
retained = ('kserve-crd', 'kserve')
required_core = {
    'clusterstoragecontainers.serving.kserve.io',
    'clusterservingruntimes.serving.kserve.io',
    'inferenceservices.serving.kserve.io',
    'servingruntimes.serving.kserve.io',
}

def command(args):
    try:
        return subprocess.run(args, check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        sys.exit(f'Cannot inspect {args[0]} resources; verify context, permissions and releases.')

def helm_documents(release, section):
    text = command(['helm', '--kube-context', context, 'get', section, release, '-n', 'kserve'])
    try:
        return [item for item in yaml.safe_load_all(text) if item is not None]
    except yaml.YAMLError:
        sys.exit(f'Cannot parse {section} for release {release}.')

def crd_names(documents, release):
    names = set()
    def visit(item):
        if not isinstance(item, dict):
            sys.exit(f'Invalid manifest document for {release}.')
        if item.get('kind') == 'List':
            children = item.get('items')
            if not isinstance(children, list):
                sys.exit(f'Invalid List in {release}.')
            for child in children:
                visit(child)
        elif item.get('kind') == 'CustomResourceDefinition':
            name = item.get('metadata', {}).get('name')
            if not isinstance(name, str) or not name:
                sys.exit(f'CRD without a valid name in {release}.')
            names.add(name)
    for item in documents:
        visit(item)
    return names

manifests = {}
for release in retired + retained:
    documents = helm_documents(release, 'manifest')
    if not documents:
        sys.exit(f'Empty manifest for {release}; verify the installed release.')
    manifests[release] = crd_names(documents, release)
    print(f'{release}: {len(manifests[release])} CRD(s) in manifest')

# Delete hooks can perform arbitrary actions; they need human review.
for release in retired:
    for hook in helm_documents(release, 'hooks'):
        if not isinstance(hook, dict):
            sys.exit(f'Invalid hook document for {release}.')
        annotations = hook.get('metadata', {}).get('annotations', {}) or {}
        events = str(annotations.get('helm.sh/hook', '')).split(',')
        if {'pre-delete', 'post-delete'} & {event.strip() for event in events}:
            sys.exit(f'{release} has delete hooks; review them before uninstalling.')

protected = set().union(*(manifests[release] for release in retained))
if not required_core <= protected:
    sys.exit('Core KServe CRDs are missing from retained manifests; stop and inspect ownership manually.')

try:
    data = json.loads(command(['kubectl', '--context', context, 'get', 'crds', '-o', 'json']))
    live = {item['metadata']['name']: item['metadata'] for item in data['items']}
except (ValueError, KeyError, TypeError):
    sys.exit('Cannot parse live CRD ownership; stop and inspect manually.')

problems = []
shared_name = 'clusterstoragecontainers.serving.kserve.io'
shared_annotations = (live.get(shared_name, {}).get('annotations', {}) or {})
if (shared_annotations.get('meta.helm.sh/release-name') != 'kserve-crd' or
        shared_annotations.get('meta.helm.sh/release-namespace') != 'kserve'):
    problems.append(f'{shared_name} is absent or not owned by kserve-crd in kserve')

for release in retired:
    for name in sorted(manifests[release]):
        if name in protected:
            problems.append(f'{name} in {release} also appears in a retained release')
        metadata = live.get(name)
        annotations = metadata.get('annotations', {}) or {} if metadata else {}
        if (annotations.get('meta.helm.sh/release-name') != release or
                annotations.get('meta.helm.sh/release-namespace') != 'kserve'):
            problems.append(f'{name} in {release} is absent or not owned by that release in kserve')

if problems:
    for problem in problems:
        print(f'STOP: {problem}', file=sys.stderr)
    sys.exit(1)
print('No shared or incorrectly owned CRDs found. Still review CRD consumers before uninstalling.')
PY
