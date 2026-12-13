#!/usr/bin/env bash
# Step 3 of the deploy path: Secret Zero, Redis, PostgreSQL, Infisical,
# Infisical operator, Crossplane, and the PostgreSQL tenant chart.
# Set DRY_RUN=1 for a client dry run.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env

export HELM_WAIT=1
CROSSPLANE_CHART_VERSION="2.3.1"

CP_VALUES="$(mktemp)"
trap 'rm -f "$CP_VALUES"' EXIT
cat > "$CP_VALUES" <<'EOF'
replicas: 1
resourcesCrossplane:
  requests:
    cpu: 50m
    memory: 64Mi
  limits:
    cpu: 500m
    memory: 256Mi
resourcesRBACManager:
  requests:
    cpu: 25m
    memory: 64Mi
  limits:
    cpu: 200m
    memory: 192Mi
EOF

echo "== Step 1: Secret Zero =="
./scripts/deploy-sec0.sh

echo "== Step 2: Redis (tier 0) =="
helm_release redis infra services/infra/redis --create-namespace

echo "== Step 3: Shared PostgreSQL (tier 0) =="
helm_release postgresql infra services/infra/postgresql --create-namespace

echo "== Step 4: Infisical (tier 0) =="
helm_release infisical infisical services/infisical/vault --create-namespace

echo "== Step 5: Infisical secrets operator (tier 0) =="
helm_release infisical-operator infisical services/infisical/operator --create-namespace

echo "== Step 6: Crossplane, provider-sql, and PostgreSQL tenant chart =="
helm repo add --force-update crossplane https://charts.crossplane.io/stable >/dev/null
helm_release crossplane infra crossplane/crossplane \
  --version "$CROSSPLANE_CHART_VERSION" -f "$CP_VALUES"

kube_apply -f services/infra/postgresql-operator/files/provider-sql.yaml
if ! is_dry_run; then
  kube wait --for=condition=healthy provider.pkg.crossplane.io/provider-sql --timeout=300s
fi

INFISICAL_PROJECT_ID_SET=0
if [ -f "$REPO_ROOT/local/infisical.yaml" ] && [ -n "${SEC0_INFISICAL_CLIENT_ID:-}" ]; then
  if grep -Eq 'projectId:[[:space:]]*"?[0-9a-fA-F-]{36}"?' "$REPO_ROOT/local/infisical.yaml" \
    && ! grep -q '00000000-0000-0000-0000-000000000000' "$REPO_ROOT/local/infisical.yaml"; then
    INFISICAL_PROJECT_ID_SET=1
  fi
fi

if [ "$INFISICAL_PROJECT_ID_SET" = "1" ]; then
  ensure_namespace n8n
  HELM_INFISICAL=1 helm_release postgresql-operator infra services/infra/postgresql-operator
else
  echo "Skipping PostgreSQL tenant provisioning until local/infisical.yaml and Infisical Phase B are configured."
  helm_release postgresql-operator infra services/infra/postgresql-operator --set provisioning.enabled=false
fi

echo "== Core data and secret platform ready =="
