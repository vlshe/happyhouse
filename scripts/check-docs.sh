#!/usr/bin/env bash
# Read-only consistency check between documentation and code.
#
# Checks:
#   1. Every chart folder appears in services/README.md and docs/service-catalog.md.
#   2. Every scripts/*.sh file appears in scripts/README.md.
#   3. Every variable in .env.example appears in docs/configuration.md (and vice versa).
#   4. Every chart/dependency version in docs/service-catalog.md matches Chart.yaml,
#      Chart.lock, global_vars.yml, TRAEFIK_CHART_VERSION, and CROSSPLANE_CHART_VERSION.
#   5. Every scripts/, services/, terraform/, ansible/, docs/, or local/ path in
#      backticks in non-vendored Markdown exists (or is an expected gitignored path).
#   6. Privacy scan: no real domain, personal path, or non-zero UUID outside upstream galaxy.yml.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

python3 - <<'PY'
import os
import re
import subprocess
import sys

CATALOG = "docs/service-catalog.md"
CONFIG = "docs/configuration.md"

GENERATED = (
    "ansible/k3s-ansible/vars/generated_vars.yml",
    "terraform/live/global.tfvars",
    "terraform/live/core-infra/terraform.tfvars",
    "terraform/live/k3s/terraform.tfvars",
    "terraform/live/core-infra/global.auto.tfvars",
    "terraform/live/k3s/global.auto.tfvars",
    "terraform/live/core-infra/terraform.tfstate",
    "terraform/live/k3s/terraform.tfstate",
    "terraform/live/core-infra/.terraform",
    "terraform/live/k3s/.terraform",
    "local/infisical.yaml",
    "local/traefik.values.yaml",
    "local/monitoring.values.yaml",
    "local/infisical.values.yaml",
    "local/jellyarr.values.yaml",
    "local/actual-budget.values.yaml",
    "local/n8n.values.yaml",
    "local/n8n-finance.yaml",
    "local/monobank-parser.values.yaml",
    "local/kredobank-parser.values.yaml",
    "local/sensitive-patterns.txt",
)

VENDORED = (
    ".specify/",
    ".agents/skills/speckit-",
    "ansible/k3s-ansible/roles/",
    "ansible/k3s-ansible/collections/",
)

errors = []


def fail(check, message):
    errors.append(f"[{check}] {message}")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def list_files():
    try:
        res = subprocess.run(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
            capture_output=True, text=True,
        )
        if res.returncode == 0:
            return [f for f in res.stdout.splitlines() if f and os.path.exists(f)]
    except OSError:
        pass
    skip = {".git", ".terraform", "charts", "node_modules", ".kilo", ".idea"}
    found = []
    for root, dirs, files in os.walk("."):
        dirs[:] = [d for d in dirs if d not in skip]
        found.extend(os.path.relpath(os.path.join(root, n), ".") for n in files)
    return found


tracked = list_files()
charts = sorted({os.path.dirname(f) for f in tracked if re.fullmatch(r"services/[^/]+/[^/]+/Chart\.yaml", f)})
charts.append("services/infra/traefik")
charts.sort()

documents = [f for f in tracked if f.endswith(".md") and not f.startswith(VENDORED)]

# --- Check 1: chart coverage in services/README.md and docs/service-catalog.md
catalog = read(CATALOG)
services_readme = read("services/README.md")
for chart in charts:
    short = chart.removeprefix("services/")
    if short not in services_readme:
        fail(1, f"services/README.md: missing entry for {chart}")
    if chart not in catalog:
        fail(1, f"{CATALOG}: missing entry for {chart}")

# --- Check 2: script rows in scripts/README.md
scripts_readme = read("scripts/README.md")
for script in sorted(f for f in tracked if re.fullmatch(r"scripts/[^/]+\.sh", f)):
    name = os.path.basename(script)
    if not re.search(r"^\| *\[`?" + re.escape(name) + r"`?\]", scripts_readme, re.M):
        fail(2, f"scripts/README.md: missing table row for {name}")

# --- Check 3: .env.example vs docs/configuration.md
env_names = re.findall(r"^(?:export +)?([A-Za-z_][A-Za-z0-9_]*)=", read(".env.example"), re.M)
section = re.search(r"^## \.env variables\s*$(.*?)(?=^## |\Z)", read(CONFIG), re.M | re.S)
if not section:
    fail(3, f"{CONFIG}: section '## .env variables' not found")
else:
    row_names = re.findall(r"^\| *`([A-Za-z_][A-Za-z0-9_]*)` *\|", section.group(1), re.M)
    for name in env_names:
        if name not in row_names:
            fail(3, f"{CONFIG}: missing row for {name} from .env.example")
    for name in row_names:
        if name not in env_names:
            fail(3, f"{CONFIG}: row {name} is not in .env.example")
    if len(set(env_names)) != len(env_names):
        fail(3, ".env.example: duplicate variable entry")


# --- Check 4: chart versions in docs/service-catalog.md
def chart_version(chart):
    m = re.search(r'^version:\s*"?([^"\s]+)"?\s*$', read(f"{chart}/Chart.yaml"), re.M)
    return m.group(1) if m else None


def lock_versions(chart):
    path = f"{chart}/Chart.lock"
    if not os.path.isfile(path):
        return {}
    return dict(re.findall(r'^- name:\s*(\S+)\n(?:  .*\n)*?  version:\s*"?([^"\s]+)"?', read(path), re.M))


def script_constant(script, name):
    m = re.search(r"^" + name + r'="([^"]+)"', read(script), re.M)
    return m.group(1) if m else None


table = re.search(r"^### Chart versions\s*$(.*?)(?=^#{2,3} |\Z)", catalog, re.M | re.S)
if not table:
    fail(4, f"{CATALOG}: section '### Chart versions' not found")
else:
    rows = []
    for line in table.group(1).splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) == 4 and not set(cells[0]) <= set("-: ") and cells[0] != "Chart folder":
            folder = re.sub(r"^\[([^\]]+)\]\(.*\)$", r"\1", cells[0]).strip("`")
            rows.append((folder, cells[1], cells[2], cells[3]))
    seen = {r[0] for r in rows}
    for chart in charts:
        if chart not in seen:
            fail(4, f"{CATALOG}: 'Chart versions' missing row for {chart}")
    for folder, version, dep, dep_ver in rows:
        if folder not in charts:
            fail(4, f"{CATALOG}: unknown chart folder {folder}")
            continue
        has_chart = os.path.isfile(f"{folder}/Chart.yaml")
        if has_chart and version != chart_version(folder):
            fail(4, f"{CATALOG}: {folder} version {version} != Chart.yaml {chart_version(folder)}")
        if not has_chart and version != "-":
            fail(4, f"{CATALOG}: {folder} has no Chart.yaml, expected '-'")
        if dep == "-":
            if lock_versions(folder):
                fail(4, f"{CATALOG}: {folder} has Chart.lock dependencies not listed")
            continue
        expected = lock_versions(folder).get(dep) if has_chart else (
            script_constant("scripts/deploy-platform.sh", "TRAEFIK_CHART_VERSION")
            if folder == "services/infra/traefik" else None
        )
        if dep_ver != expected:
            fail(4, f"{CATALOG}: {folder} dependency {dep} version {dep_ver} != {expected}")
    for chart in charts:
        for dep in lock_versions(chart):
            if (chart, dep) not in {(r[0], r[2]) for r in rows}:
                fail(4, f"{CATALOG}: missing dependency row ({chart}, {dep})")

cp_ver = script_constant("scripts/deploy-core-data.sh", "CROSSPLANE_CHART_VERSION")
if not cp_ver or not re.search(r"^\|.*crossplane.*\b" + re.escape(cp_ver) + r"\b", catalog, re.M):
    fail(4, f"{CATALOG}: missing crossplane version {cp_ver}")

gvars = read("global_vars.yml")
for label, pat in (("K3s", r'^\s*version:\s*"?([^"\s]+)"?'), ("kube-vip", r'^\s*kube_vip:\s*"?([^"\s]+)"?')):
    m = re.search(pat, gvars, re.M)
    ver = m.group(1) if m else None
    if not ver or not re.search(r"^\| *" + re.escape(label) + r" *\| *`" + re.escape(ver) + r"`", catalog, re.M):
        fail(4, f"{CATALOG}: {label} version does not match global_vars.yml ({ver})")

# --- Check 5: backticked repository paths exist
PATH_RE = re.compile(r"(?<![\w./-])((?:scripts|services|terraform|ansible|docs|local)/[A-Za-z0-9_./-]*[A-Za-z0-9_/-])")
CHART_REFS = {"traefik/traefik", "crossplane/crossplane", "bitnami/redis", "bitnami/postgresql"}
for doc in documents:
    for span in re.findall(r"`([^`\n]+)`", read(doc)):
        if re.search(r"[<>*{}$=,: ]", span):
            continue
        for path in PATH_RE.findall(span):
            path = path.rstrip("/.")
            if path in CHART_REFS or path.startswith("specs/NNN"):
                continue
            if path.startswith(GENERATED) or os.path.exists(path):
                continue
            if os.path.exists(os.path.join(os.path.dirname(doc), path)):
                continue
            fail(5, f"{doc}: path `{path}` does not exist")

# --- Check 6: privacy & placeholder UUID check across tracked text files
ID_RE = re.compile(r"theoldone|vshe2|anaconda|Odesa", re.I)
UUID_RE = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I)
for f in tracked:
    if f == "scripts/check-docs.sh":
        continue
    try:
        text = read(f)
    except UnicodeDecodeError:
        continue
    m = ID_RE.search(text)
    if m:
        fail(6, f"{f}: forbidden identifier '{m.group(0)}'")
    for u in UUID_RE.findall(text):
        if u != "00000000-0000-0000-0000-000000000000":
            fail(6, f"{f}: non-placeholder UUID '{u}'")

if errors:
    print(f"check-docs: {len(errors)} error(s)")
    for err in errors:
        print("  " + err)
    sys.exit(1)

print(f"check-docs: pass ({len(charts)} charts, {len(documents)} docs, {len(env_names)} env vars)")
PY
