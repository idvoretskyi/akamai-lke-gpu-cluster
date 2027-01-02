#!/usr/bin/env bash
# Exercise the documented finalizer command with mocked kubectl, never a cluster.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH" MOCK_DIR="$tmp" CTX=test-context

awk '/^# Strip finalizers from verified Helm-owned presets only\./ {copy=1} copy && /^```/ {exit} copy {print}' \
  "$root/docs/remove-unused-serving.md" > "$tmp/command.sh"
[[ -s "$tmp/command.sh" ]]
cat > "$tmp/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  '--context test-context get llminferenceserviceconfigs.serving.kserve.io -A -o json') cat "$MOCK_DIR/configs.json" ;;
  '--context test-context patch llminferenceserviceconfigs.serving.kserve.io config -n kserve --type json -p '*)
    printf '%s\n' "${!#}" >> "$MOCK_DIR/patches" ;;
  *) echo "unexpected kubectl call" >&2; exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/kubectl"

make_config() {
  jq -n --arg name "$1" --arg release_ns "$2" --arg object_ns "$3" '
    {items:[{metadata:{name:"config",namespace:$object_ns,resourceVersion:"123",
      annotations:{"meta.helm.sh/release-name":$name,"meta.helm.sh/release-namespace":$release_ns},
      finalizers:["serving.kserve.io/llmisvcconfig-finalizer","example.org/other"]}}]}' > "$tmp/configs.json"
}
make_config kserve-runtime-configs kserve kserve
bash "$tmp/command.sh"
jq -e '.[0] == {op:"test",path:"/metadata/resourceVersion",value:"123"} and
  .[1] == {op:"replace",path:"/metadata/finalizers",value:["example.org/other"]}' "$tmp/patches" >/dev/null

for variant in release namespace object; do
  case "$variant" in
    release) make_config other kserve kserve ;;
    namespace) make_config kserve-runtime-configs elsewhere kserve ;;
    object) make_config kserve-runtime-configs kserve elsewhere ;;
  esac
  : > "$tmp/patches"
  if bash "$tmp/command.sh" > /dev/null 2>&1; then
    echo "migration command accepted wrong $variant" >&2; exit 1
  fi
  [[ ! -s "$tmp/patches" ]]
done
echo 'migration guide finalizer command: OK'
