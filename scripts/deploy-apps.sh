#!/usr/bin/env bash
# Step 5 of the deploy path: the application releases.
# Step 4 is the manual Infisical configuration (see docs/guides/bootstrap-walkthrough.md).
# This script changes the cluster. Set DRY_RUN=1 for a run with no change.
# The script does not wait for the pods. Check them after the run.
#
# Optional: KUBE_CONTEXT, local/infisical.yaml, local/jellyarr.values.yaml,
# local/actual-budget.values.yaml, local/n8n.values.yaml, local/statement-parser.values.yaml.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env

echo "== Step 1: Media stack (release jellyarr) =="
# The jellyarr chart has its own Namespace object for media. Helm stores the
# release record in that namespace, so the namespace must exist first. The
# ownership metadata lets Helm adopt the namespace into the release.
if ! kube get namespace media >/dev/null 2>&1; then
  kube create namespace media --dry-run=client -o yaml \
    | kube label --local -f - app.kubernetes.io/managed-by=Helm -o yaml \
    | kube annotate --local -f - meta.helm.sh/release-name=jellyarr \
        meta.helm.sh/release-namespace=media -o yaml \
    | kube_apply -f -
fi
helm_release jellyarr media services/apps/jellyarr

echo "== Step 2: Actual Budget =="
HELM_INFISICAL=1 helm_release actual-budget default services/apps/actual-budget

echo "== Step 3: n8n =="
ensure_namespace n8n
HELM_INFISICAL=1 helm_release postgresql-operator infra services/infra/postgresql-operator
HELM_INFISICAL=1 helm_release n8n n8n services/apps/n8n
helm_release statement-parser n8n services/apps/statement-parser

echo "== Application releases applied =="
