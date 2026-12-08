#!/usr/bin/env bash
# Check that the machine identity can write and read a secret in Infisical.
# The script writes one test key (TEST_SC002) to the project. It does not change the cluster.
#
# Required: INFISICAL_API_URL, INFISICAL_PROJECT_ID, SEC0_INFISICAL_CLIENT_ID,
# SEC0_INFISICAL_CLIENT_SECRET (see .env.example), and the `infisical` CLI.
# Optional: INFISICAL_ENV_SLUG (default: dev).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env
require_vars INFISICAL_API_URL INFISICAL_PROJECT_ID \
  SEC0_INFISICAL_CLIENT_ID SEC0_INFISICAL_CLIENT_SECRET

ENV_SLUG="${INFISICAL_ENV_SLUG:-dev}"

TOKEN="$(curl -sS -X POST "$INFISICAL_API_URL/v1/auth/universal-auth/login" \
  -H "Content-Type: application/json" \
  -d "{\"clientId\":\"${SEC0_INFISICAL_CLIENT_ID}\",\"clientSecret\":\"${SEC0_INFISICAL_CLIENT_SECRET}\"}" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['accessToken'])")"

infisical secrets set TEST_SC002=ok \
  --projectId "$INFISICAL_PROJECT_ID" --env "$ENV_SLUG" \
  --token "$TOKEN" --domain "$INFISICAL_API_URL" --silent
infisical secrets get TEST_SC002 \
  --projectId "$INFISICAL_PROJECT_ID" --env "$ENV_SLUG" --plain \
  --token "$TOKEN" --domain "$INFISICAL_API_URL" --silent | grep -q '^ok$'
echo "Infisical write and read check: PASS"
