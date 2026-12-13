#!/usr/bin/env bash
# AI privacy and sensitive-config diff reviewer.
# Runs on pre-push (or manually on staged changes / a git range) to catch real
# homelab configs, domains, PII, or secrets before they reach the remote repo.
#
# Usage:
#   scripts/ai-privacy-review.sh [--staged | --range <git-range>]
#
# Environment variables:
#   AI_REVIEW_CLI            Force CLI backend: "claude" or "kilo" (default: auto)
#   SKIP_AI_PRIVACY_REVIEW=1 Bypass this check in an emergency
set -euo pipefail

if [[ "${SKIP_AI_PRIVACY_REVIEW:-0}" == "1" ]]; then
  echo "ai-privacy-review: skipped (SKIP_AI_PRIVACY_REVIEW=1)"
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

MODE="auto"
RANGE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --staged)
      MODE="staged"
      shift
      ;;
    --range)
      MODE="range"
      RANGE="${2:-}"
      if [[ -z "$RANGE" ]]; then
        echo "ai-privacy-review: --range requires a git revision range" >&2
        exit 2
      fi
      shift 2
      ;;
    -h|--help)
      sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ai-privacy-review: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

get_diff() {
  if [[ "$MODE" == "staged" ]]; then
    git diff --cached --no-color
    return
  fi

  if [[ "$MODE" == "range" ]]; then
    git diff --no-color "$RANGE"
    return
  fi

  # Pre-push / auto mode: diff outgoing commits against upstream if present.
  if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    git diff --no-color '@{u}..HEAD'
  elif git rev-parse --verify origin/main >/dev/null 2>&1; then
    git diff --no-color 'origin/main..HEAD'
  else
    git diff --cached --no-color
  fi
}

DIFF_CONTENT="$(get_diff)"
if [[ -z "$DIFF_CONTENT" ]]; then
  echo "ai-privacy-review: pass (empty diff)"
  exit 0
fi

CLI="${AI_REVIEW_CLI:-}"
if [[ -z "$CLI" ]]; then
  if command -v claude >/dev/null 2>&1; then
    CLI="claude"
  elif command -v kilo >/dev/null 2>&1; then
    CLI="kilo"
  else
    echo "ai-privacy-review: neither 'claude' nor 'kilo' CLI is installed." >&2
    echo "Install one of them or set SKIP_AI_PRIVACY_REVIEW=1 to bypass." >&2
    exit 1
  fi
fi

PROMPT="$(cat <<'EOF'
You are a strict security and privacy gate for a public homelab portfolio repository ("happyhouse").
All real homelab configurations must stay local (gitignored in local/ or .env).
Only generic templates, placeholder values, and service/feature descriptions may go to the remote repo.

Review the git diff below and check ONLY added/modified lines for:
1. Real domain names (anything personal/private; allowed: example.com, example.org, and public upstream software/docs domains like github.com, k3s.io, traefik.io, helm.sh, infisical.com, etc.).
2. Personal identifiable information (real names, emails, local usernames, personal home paths like /home/<user> or /Users/<user>, phone numbers, cities/addresses).
3. Secrets, credentials, API tokens, passwords, private keys, certificates, or real non-zero UUIDs (e.g. real Infisical project IDs).
4. Public IP addresses or real external endpoints.
5. Real local-only homelab overrides that belong in local/ or .env instead of tracked files.

Explicitly ALLOWED (do NOT flag these):
- example.com and 00000000-0000-0000-0000-000000000000
- Private RFC1918 LAN addresses (10.0.2.x, 10.0.3.x, 10.x.x.x)
- Generic service names, Helm chart defaults, and architecture/feature descriptions

Respond with EXACTLY one of these two formats and nothing else:
- If the diff is safe:
  PASS
- If the diff contains any sensitive data or real config:
  FAIL
  - <file>: <short description of the finding>
EOF
)"

# Limit diff size sent to the model to avoid exceeding context limits on huge commits.
MAX_BYTES=120000
if [[ "${#DIFF_CONTENT}" -gt "$MAX_BYTES" ]]; then
  DIFF_CONTENT="${DIFF_CONTENT:0:$MAX_BYTES}
... [diff truncated at ${MAX_BYTES} bytes] ..."
fi

FULL_INPUT="${PROMPT}

--- GIT DIFF ---
${DIFF_CONTENT}"

echo "ai-privacy-review: reviewing diff with ${CLI}..."

if [[ "$CLI" == "claude" ]]; then
  RESULT="$(printf '%s' "$FULL_INPUT" | claude -p --no-session-persistence 2>&1)" || {
    echo "ai-privacy-review: claude CLI failed:" >&2
    echo "$RESULT" >&2
    exit 1
  }
elif [[ "$CLI" == "kilo" ]]; then
  RESULT="$(kilo run "$FULL_INPUT" 2>&1)" || {
    echo "ai-privacy-review: kilo CLI failed:" >&2
    echo "$RESULT" >&2
    exit 1
  }
else
  echo "ai-privacy-review: unsupported AI_REVIEW_CLI='$CLI' (expected 'claude' or 'kilo')" >&2
  exit 2
fi

FIRST_LINE="$(printf '%s\n' "$RESULT" | sed '/^[[:space:]]*$/d' | head -n 1 | tr -d '\r')"

if [[ "$FIRST_LINE" == "PASS" ]]; then
  echo "ai-privacy-review: PASS"
  exit 0
fi

echo "ai-privacy-review: BLOCKED" >&2
echo "$RESULT" >&2
exit 1
