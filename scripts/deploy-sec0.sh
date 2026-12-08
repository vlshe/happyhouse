#!/usr/bin/env bash
# Secret Zero: create the bootstrap Secrets from the variables in .env.
# Phase A creates the database, Redis, and Infisical keys.
# Phase B adds the operator credentials. Run the script again after you create
# the Infisical machine identity.
# This script changes the cluster. Set DRY_RUN=1 for a run with no change.
#
# Required: the SEC0_* variables and INFISICAL_SITE_URL (see .env.example).
# Optional: KUBE_CONTEXT, SEC0_INFISICAL_CLIENT_ID, SEC0_INFISICAL_CLIENT_SECRET.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env
require_vars \
  SEC0_POSTGRES_PASSWORD \
  SEC0_POSTGRES_INFISICAL_PASSWORD \
  SEC0_REDIS_PASSWORD \
  SEC0_INFISICAL_AUTH_SECRET \
  SEC0_INFISICAL_ENCRYPTION_KEY \
  INFISICAL_SITE_URL

ensure_namespace infra
ensure_namespace infisical

# envsubst replaces only the variables in these lists.
# shellcheck disable=SC2016
VARS_INFRA='$SEC0_POSTGRES_PASSWORD $SEC0_POSTGRES_INFISICAL_PASSWORD $SEC0_REDIS_PASSWORD'
# shellcheck disable=SC2016
VARS_INFISICAL='$SEC0_POSTGRES_INFISICAL_PASSWORD $SEC0_REDIS_PASSWORD $SEC0_INFISICAL_AUTH_SECRET $SEC0_INFISICAL_ENCRYPTION_KEY $INFISICAL_SITE_URL'
# shellcheck disable=SC2016
VARS_OPERATOR='$SEC0_INFISICAL_CLIENT_ID $SEC0_INFISICAL_CLIENT_SECRET'

envsubst "$VARS_INFRA" < services/infra/sec0-template.yaml | kube_apply -f -
envsubst "$VARS_INFISICAL" < services/infisical/sec0-template.yaml | kube_apply -f -

if [ -n "${SEC0_INFISICAL_CLIENT_ID:-}" ] && [ -n "${SEC0_INFISICAL_CLIENT_SECRET:-}" ]; then
  envsubst "$VARS_OPERATOR" < services/infisical/sec0-operator-auth-template.yaml | kube_apply -f -
  echo "Secret Zero applied: phase A and phase B (operator credentials)."
else
  echo "Secret Zero applied: phase A only."
  echo "Create the Infisical machine identity, set SEC0_INFISICAL_CLIENT_ID and SEC0_INFISICAL_CLIENT_SECRET in .env, then run this script again."
fi
