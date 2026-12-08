#!/usr/bin/env bash
# Step 2 of the deploy path: storage, cluster ingress, and monitoring.
# Set DRY_RUN=1 for a client dry run. Does not wait for pods.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env

TRAEFIK_CHART_VERSION="39.0.8"

NFS_VALUES="$(mktemp)"
trap 'rm -f "$NFS_VALUES"' EXIT
cat > "$NFS_VALUES" <<EOF
nfs-storage:
  server: "$(global_var omv_ip)"
  appdata_share: "$(global_var nfs_appdata_share_path)"
  media_share: "$(global_var nfs_media_share_path)"
EOF

echo "== Step 1: NFS CSI driver and NFS storage (release init-meta) =="
ensure_namespace infra
helm_release init-meta default services/infra/init-meta -f "$NFS_VALUES"

echo "== Step 2: Traefik (cluster ingress) =="
helm repo add --force-update traefik https://traefik.github.io/charts >/dev/null
helm_release traefik traefik traefik/traefik \
  --version "$TRAEFIK_CHART_VERSION" --create-namespace \
  -f services/infra/traefik/values.yaml

echo "== Step 3: Monitoring (Prometheus, Grafana, Alertmanager) =="
helm_release monitoring monitoring services/infra/monitoring --create-namespace

echo "== Platform releases applied =="
