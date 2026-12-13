#!/usr/bin/env bash
# Deterministic privacy and sensitive-config guardrail.
# Blocks forbidden local/secret files and scans diffs or tracked files for
# real UUIDs, personal home paths, personal emails, and local deny-list patterns.
#
# Usage:
#   scripts/check-sensitive-data.sh [--staged | --all | --range <git-range>]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

MODE="staged"
RANGE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --staged)
      MODE="staged"
      shift
      ;;
    --all)
      MODE="all"
      shift
      ;;
    --range)
      MODE="range"
      RANGE="${2:-}"
      if [[ -z "$RANGE" ]]; then
        echo "check-sensitive-data: --range requires a git revision range" >&2
        exit 2
      fi
      shift 2
      ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "check-sensitive-data: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

python3 - "$MODE" "$RANGE" <<'PY'
import os
import re
import subprocess
import sys

mode = sys.argv[1]
rev_range = sys.argv[2]

PLACEHOLDER_UUID_RE = re.compile(r"^00000000-0000-0000-0000-0000000000[0-9a-f]{2}$", re.I)
UUID_RE = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I)
HOME_PATH_RE = re.compile(
    r"(?:/home/[A-Za-z0-9._-]+|/Users/[A-Za-z0-9._-]+|[A-Za-z]:\\Users\\[A-Za-z0-9._-]+)"
)
SAFE_HOME_PATHS = {
    "/home/user",
    "/home/ubuntu",
    "/home/runner",
    "/home/ansible",
    "/home/k3s",
    "/home/root",
    "/home/app",
    "/home/node",
    "/Users/user",
    "/Users/runner",
}
EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+-]+@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b")
SAFE_EMAIL_DOMAINS = {
    "example.com",
    "example.org",
    "example.net",
    "users.noreply.github.com",
    "localhost",
}

VENDORED_PREFIXES = (
    ".specify/",
    ".agents/skills/speckit-",
    "ansible/k3s-ansible/roles/",
    "ansible/k3s-ansible/collections/",
    "ansible/k3s-ansible/meta/",
    "ansible/k3s-ansible/galaxy.yml",
    "ansible/k3s-ansible/LICENSE",
)

FORBIDDEN_PATH_PATTERNS = [
    (re.compile(r"(^|/)\.env($|\.(?!example$))"), "environment file (.env*)"),
    (re.compile(r"^local/(?!README\.md$|[^/]+\.example\.(yaml|sql|txt)$)"), "local override file"),
    (re.compile(r"\.tfvars$"), "Terraform tfvars file (use *.tfvars.example)"),
    (re.compile(r"\.tfstate($|\.)"), "Terraform state file"),
    (re.compile(r"(^|/)tfplan$|\.tfplan$"), "Terraform plan file"),
    (re.compile(r"\.secret\.yaml$"), "secret YAML file"),
    (re.compile(r"^secrets/"), "secrets directory"),
    (re.compile(r"\.(key|crt|pem|p12)$"), "key or certificate file"),
    (re.compile(r"(^|/)kubeconfig"), "kubeconfig file"),
    (re.compile(r"^ansible/k3s-ansible/vars/generated_vars\.yml$"), "generated Ansible vars file"),
]


def run_git(args):
    res = subprocess.run(["git", *args], capture_output=True, text=True)
    if res.returncode != 0:
        sys.stderr.write(res.stderr)
        sys.exit(res.returncode)
    return res.stdout


def load_local_patterns():
    path = "local/sensitive-patterns.txt"
    patterns = []
    if not os.path.isfile(path):
        return patterns
    with open(path, encoding="utf-8") as handle:
        for lineno, raw in enumerate(handle, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("regex:"):
                expr = line[len("regex:"):].strip()
                try:
                    patterns.append((re.compile(expr, re.I), f"local/sensitive-patterns.txt:{lineno}"))
                except re.error as err:
                    sys.stderr.write(f"check-sensitive-data: invalid regex in {path}:{lineno}: {err}\n")
                    sys.exit(2)
            else:
                patterns.append((re.compile(re.escape(line), re.I), f"local/sensitive-patterns.txt:{lineno}"))
    return patterns


def is_vendored(path):
    return path.startswith(VENDORED_PREFIXES)


def check_forbidden_paths(paths, findings):
    for path in paths:
        for regex, reason in FORBIDDEN_PATH_PATTERNS:
            if regex.search(path):
                findings.append(f"[forbidden-path] {path}: {reason}")
                break


def scan_line(path, lineno, line, local_patterns, findings):
    if path in ("scripts/check-sensitive-data.sh", "scripts/check-docs.sh"):
        return

    for u in UUID_RE.findall(line):
        if not PLACEHOLDER_UUID_RE.match(u):
            findings.append(f"[uuid] {path}:{lineno}: non-placeholder UUID '{u}'")

    for m in HOME_PATH_RE.findall(line):
        if m not in SAFE_HOME_PATHS:
            findings.append(f"[home-path] {path}:{lineno}: personal home path '{m}'")

    if not is_vendored(path):
        for m in EMAIL_RE.finditer(line):
            domain = m.group(1).lower()
            if domain not in SAFE_EMAIL_DOMAINS:
                findings.append(f"[email] {path}:{lineno}: email address '{m.group(0)}'")

    for regex, source in local_patterns:
        if regex.search(line):
            findings.append(f"[local-pattern] {path}:{lineno}: matched rule from {source}")


def scan_diff(diff_text, local_patterns, findings):
    current_file = None
    current_line = 0
    for raw in diff_text.splitlines():
        if raw.startswith("+++ b/"):
            current_file = raw[6:]
            continue
        if raw.startswith("@@ "):
            m = re.search(r"\+(\d+)", raw)
            current_line = int(m.group(1)) if m else 0
            continue
        if current_file is None:
            continue
        if raw.startswith("+") and not raw.startswith("+++"):
            scan_line(current_file, current_line, raw[1:], local_patterns, findings)
            current_line += 1
        elif not raw.startswith("-"):
            current_line += 1


local_patterns = load_local_patterns()
findings = []

if mode == "staged":
    files = [f for f in run_git(["diff", "--cached", "--name-only", "--diff-filter=ACMR"]).splitlines() if f]
    check_forbidden_paths(files, findings)
    if files:
        diff_text = run_git(["diff", "--cached", "-U0", "--no-color", "--", *files])
        scan_diff(diff_text, local_patterns, findings)
elif mode == "range":
    files = [f for f in run_git(["diff", "--name-only", "--diff-filter=ACMR", rev_range]).splitlines() if f]
    check_forbidden_paths(files, findings)
    if files:
        diff_text = run_git(["diff", "-U0", "--no-color", rev_range, "--", *files])
        scan_diff(diff_text, local_patterns, findings)
else:
    files = [f for f in run_git(["ls-files"]).splitlines() if f and os.path.isfile(f)]
    check_forbidden_paths(files, findings)
    for path in files:
        try:
            with open(path, encoding="utf-8") as handle:
                for lineno, line in enumerate(handle, 1):
                    scan_line(path, lineno, line.rstrip("\n"), local_patterns, findings)
        except UnicodeDecodeError:
            continue

if findings:
    print(f"check-sensitive-data: BLOCKED ({len(findings)} finding(s))")
    for item in findings:
        print("  " + item)
    sys.exit(1)

print(f"check-sensitive-data: pass ({mode}, {len(files)} file(s) checked)")
PY
