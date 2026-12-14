#!/usr/bin/env bash
# Validate, import, and export n8n workflow JSON files.
#
# Usage:
#   scripts/n8n-workflows.sh check [dir]
#   scripts/n8n-workflows.sh import [dir]
#   scripts/n8n-workflows.sh export <workflow-id> <output-file>
#
# The default directory is services/apps/n8n/workflows.
# Tracked workflow files contain __KEY__ placeholders. The values are in local/n8n-finance.yaml.
# The file local/n8n-finance.example.yaml lists all allowed keys.
#
# Environment:
#   KUBE_CONTEXT  Optional kube context for kubectl.
#   DRY_RUN       Set to 1 to substitute the placeholders and list the files without the cluster.
#   N8N_NAMESPACE Namespace of the n8n pod (default: n8n).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DEFAULT_DIR="services/apps/n8n/workflows"
EXAMPLE_FILE="local/n8n-finance.example.yaml"
LOCAL_FILE="local/n8n-finance.yaml"
N8N_NAMESPACE="${N8N_NAMESPACE:-n8n}"
N8N_POD_SELECTOR="app.kubernetes.io/name=n8n,app.kubernetes.io/component=main"
N8N_CONTAINER="n8n"

usage() {
  sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# resolve_dir <dir>: print an absolute directory path (relative paths start at the repository root).
resolve_dir() {
  local dir="${1:-$DEFAULT_DIR}"
  case "$dir" in
    /*) ;;
    *) dir="$REPO_ROOT/$dir" ;;
  esac
  if [ ! -d "$dir" ]; then
    echo "ERROR: directory not found: $dir" >&2
    exit 1
  fi
  printf '%s' "$dir"
}

# workflow_py <mode> [args...]: run the Python helper for check, substitute, or normalize.
workflow_py() {
  REPO_ROOT="$REPO_ROOT" EXAMPLE_FILE="$EXAMPLE_FILE" LOCAL_FILE="$LOCAL_FILE" \
    python3 - "$@" <<'PY'
import json
import os
import re
import sys

REPO_ROOT = os.environ["REPO_ROOT"]
EXAMPLE_FILE = os.path.join(REPO_ROOT, os.environ["EXAMPLE_FILE"])
LOCAL_FILE = os.path.join(REPO_ROOT, os.environ["LOCAL_FILE"])

PLACEHOLDER_RE = re.compile(r"__[A-Z][A-Z0-9_]*__")
UUID_RE = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I)
ZERO_UUID = "00000000-0000-0000-0000-000000000000"
CRED_ID_RE = re.compile(r"^__CRED_[A-Z0-9_]+__$")
KEY_LINE_RE = re.compile(r"""^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(?:"([^"]*)"|'([^']*)'|([^#\s][^#]*?))?\s*(?:#.*)?$""")


def load_flat_yaml(path):
    """Read a flat KEY: "value" file without third-party packages."""
    values = {}
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            text = line.rstrip("\n")
            if not text.strip() or text.lstrip().startswith("#"):
                continue
            match = KEY_LINE_RE.match(text)
            if not match:
                raise ValueError(f"{path}:{number}: not a flat KEY: value line")
            key = match.group(1)
            value = next((g for g in match.groups()[1:] if g is not None), "")
            values[key] = value
    return values


def check_file(path, allowed_keys):
    errors = []
    with open(path, encoding="utf-8") as handle:
        raw = handle.read()
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        return [f"invalid JSON: {exc}"]
    if not isinstance(data, dict):
        return ["top level must be a JSON object"]

    for key in ("id", "name"):
        if not isinstance(data.get(key), str) or not data[key]:
            errors.append(f"'{key}' must be a non-empty string")
    nodes = data.get("nodes")
    if not isinstance(nodes, list):
        errors.append("'nodes' must be a list")
        nodes = []
    connections = data.get("connections")
    if not isinstance(connections, dict):
        errors.append("'connections' must be an object")
        connections = {}
    if data.get("active") is not False:
        errors.append("'active' must be false")
    settings = data.get("settings")
    if not isinstance(settings, dict) or settings.get("timezone") != "__WORKFLOW_TIMEZONE__":
        errors.append("'settings.timezone' must be '__WORKFLOW_TIMEZONE__'")

    for forbidden in ("pinData", "versionId"):
        if forbidden in data:
            errors.append(f"forbidden key '{forbidden}'")
    meta = data.get("meta")
    if isinstance(meta, dict) and "instanceId" in meta:
        errors.append("forbidden key 'meta.instanceId'")

    for uuid in sorted(set(UUID_RE.findall(raw))):
        if uuid.lower() != ZERO_UUID:
            errors.append(f"non-placeholder UUID '{uuid}'")

    ids = set()
    names = set()
    for index, node in enumerate(nodes):
        if not isinstance(node, dict):
            errors.append(f"node {index} must be an object")
            continue
        node_id = node.get("id")
        if not isinstance(node_id, str) or not node_id:
            errors.append(f"node {index} has an empty or missing 'id'")
        elif node_id in ids:
            errors.append(f"duplicate node id '{node_id}'")
        else:
            ids.add(node_id)
        name = node.get("name")
        if not isinstance(name, str) or not name:
            errors.append(f"node {index} has an empty or missing 'name'")
        elif name in names:
            errors.append(f"duplicate node name '{name}'")
        else:
            names.add(name)
        credentials = node.get("credentials", {})
        if not isinstance(credentials, dict):
            errors.append(f"node '{name}': 'credentials' must be an object")
            continue
        for cred_type, cred in credentials.items():
            cred_id = cred.get("id") if isinstance(cred, dict) else None
            if not isinstance(cred_id, str) or not CRED_ID_RE.match(cred_id):
                errors.append(
                    f"node '{name}': credential '{cred_type}' id must be a __CRED_*__ placeholder"
                )

    for source, outputs in connections.items():
        if source not in names:
            errors.append(f"connection source '{source}' is not a node name")
        if not isinstance(outputs, dict):
            errors.append(f"connection '{source}' must be an object")
            continue
        for conn_type, branches in outputs.items():
            if not isinstance(branches, list):
                errors.append(f"connection '{source}.{conn_type}' must be a list")
                continue
            for branch in branches:
                for link in branch or []:
                    target = link.get("node") if isinstance(link, dict) else None
                    if target not in names:
                        errors.append(f"connection target '{target}' (from '{source}') is not a node name")

    for token in sorted(set(PLACEHOLDER_RE.findall(raw))):
        if token[2:-2] not in allowed_keys:
            errors.append(f"unknown placeholder '{token}' (not in {os.environ['EXAMPLE_FILE']})")
    return errors


def find_files(directory):
    matches = []
    for root, _, names in os.walk(directory):
        for name in names:
            if name.endswith(".json"):
                matches.append(os.path.join(root, name))
    return sorted(matches)


def mode_check(directory):
    allowed = set(load_flat_yaml(EXAMPLE_FILE))
    files = find_files(directory)
    if not files:
        print(f"ERROR: no *.json files in {directory}", file=sys.stderr)
        return 1
    failed = 0
    for path in files:
        errors = check_file(path, allowed)
        label = os.path.relpath(path, REPO_ROOT)
        if errors:
            failed += 1
            print(f"FAIL {label}")
            for error in errors:
                print(f"  - {error}")
        else:
            print(f"ok   {label}")
    if failed:
        print(f"n8n-workflows check: {failed} of {len(files)} file(s) failed")
        return 1
    print(f"n8n-workflows check: pass ({len(files)} file(s))")
    return 0


def mode_substitute(source, target):
    if not os.path.isfile(LOCAL_FILE):
        print(f"ERROR: {os.environ['LOCAL_FILE']} not found. Copy {os.environ['EXAMPLE_FILE']} and set the values.",
              file=sys.stderr)
        return 1
    values = load_flat_yaml(LOCAL_FILE)
    problems = []
    for key, value in values.items():
        if not value or value.startswith("replace-with-"):
            problems.append(f"{key}: value is empty or still a replace-with- placeholder")
    if problems:
        for problem in problems:
            print(f"ERROR: {problem}", file=sys.stderr)
        return 1

    files = find_files(source)
    if not files:
        print(f"ERROR: no *.json files in {source}", file=sys.stderr)
        return 1
    for path in files:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()

        def replace(match):
            key = match.group(0)[2:-2]
            if key not in values:
                return match.group(0)
            # Escape the value so it stays valid inside a JSON string.
            return json.dumps(values[key])[1:-1]

        text = PLACEHOLDER_RE.sub(replace, text)
        remaining = sorted(set(PLACEHOLDER_RE.findall(text)))
        if remaining:
            print(f"ERROR: {os.path.basename(path)}: unresolved placeholder(s): {', '.join(remaining)}",
                  file=sys.stderr)
            return 1
        json.loads(text)
        with open(os.path.join(target, os.path.basename(path)), "w", encoding="utf-8") as handle:
            handle.write(text)
        print(os.path.join(target, os.path.basename(path)))
    return 0


def mode_normalize(source, target):
    with open(source, encoding="utf-8") as handle:
        data = json.load(handle)
    if isinstance(data, list):
        if len(data) != 1:
            print(f"ERROR: expected one workflow, found {len(data)}", file=sys.stderr)
            return 1
        data = data[0]
    if not isinstance(data, dict):
        print("ERROR: export is not a JSON object", file=sys.stderr)
        return 1
    data.pop("versionId", None)
    data.pop("pinData", None)
    meta = data.get("meta")
    if isinstance(meta, dict):
        meta.pop("instanceId", None)
        if not meta:
            data.pop("meta")
    data["active"] = False

    text = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    # Replace real IDs with placeholders so the tracked file stays free of local values.
    if os.path.isfile(LOCAL_FILE):
        values = load_flat_yaml(LOCAL_FILE)
        for key, value in sorted(values.items(), key=lambda item: -len(item[1])):
            if value and not value.startswith("replace-with-"):
                text = text.replace(json.dumps(value)[1:-1], f"__{key}__")
    else:
        print(f"WARN: {os.environ['LOCAL_FILE']} not found. Real IDs stay in the export.", file=sys.stderr)
    with open(target, "w", encoding="utf-8") as handle:
        handle.write(text)
    return 0


def main(argv):
    mode = argv[0]
    if mode == "check":
        return mode_check(argv[1])
    if mode == "substitute":
        return mode_substitute(argv[1], argv[2])
    if mode == "normalize":
        return mode_normalize(argv[1], argv[2])
    print(f"ERROR: unknown mode {mode}", file=sys.stderr)
    return 2


sys.exit(main(sys.argv[1:]))
PY
}

# n8n_pod: print the name of the n8n main pod.
n8n_pod() {
  local pod
  pod="$(kube -n "$N8N_NAMESPACE" get pod -l "$N8N_POD_SELECTOR" \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
  if [ -z "$pod" ]; then
    echo "ERROR: no running n8n pod in namespace ${N8N_NAMESPACE}" >&2
    exit 1
  fi
  printf '%s' "$pod"
}

cmd_check() {
  local dir
  dir="$(resolve_dir "${1:-}")"
  workflow_py check "$dir"
}

CLEANUP_PATH=""
cleanup() {
  if [ -n "$CLEANUP_PATH" ]; then
    rm -rf "$CLEANUP_PATH"
  fi
}
trap cleanup EXIT

cmd_import() {
  local dir tmp
  dir="$(resolve_dir "${1:-}")"
  workflow_py check "$dir" || exit 1

  tmp="$(mktemp -d /tmp/n8n-workflows.XXXXXX)"
  CLEANUP_PATH="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/out"
  workflow_py substitute "$dir" "$tmp/out" > "$tmp/list" || exit 1

  if is_dry_run; then
    echo "dry run: substituted workflow files:"
    cat "$tmp/list"
    return 0
  fi

  local pod remote_dir
  pod="$(n8n_pod)"
  remote_dir="/tmp/n8n-workflows-import"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- rm -rf "$remote_dir"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- mkdir -p "$remote_dir"
  local file
  while read -r file; do
    kube -n "$N8N_NAMESPACE" cp -c "$N8N_CONTAINER" "$file" "${N8N_NAMESPACE}/${pod}:${remote_dir}/$(basename "$file")"
  done < "$tmp/list"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- \
    n8n import:workflow --separate --input="$remote_dir"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- rm -rf "$remote_dir"
  echo "imported workflows from ${dir} into ${N8N_NAMESPACE}/${pod}"
}

cmd_export() {
  local id="${1:-}" out="${2:-}"
  if [ -z "$id" ] || [ -z "$out" ]; then
    usage
  fi
  local pod remote_file tmp
  pod="$(n8n_pod)"
  remote_file="/tmp/n8n-workflow-export.json"
  tmp="$(mktemp /tmp/n8n-export.XXXXXX)"
  CLEANUP_PATH="$tmp"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- \
    n8n export:workflow --id="$id" --output="$remote_file"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- cat "$remote_file" > "$tmp"
  kube -n "$N8N_NAMESPACE" exec "$pod" -c "$N8N_CONTAINER" -- rm -f "$remote_file"
  workflow_py normalize "$tmp" "$out"
  echo "exported workflow ${id} to ${out}"
}

main() {
  local command="${1:-}"
  [ -n "$command" ] || usage
  shift
  case "$command" in
    check) cmd_check "$@" ;;
    import) cmd_import "$@" ;;
    export) cmd_export "$@" ;;
    *) usage ;;
  esac
}

main "$@"
