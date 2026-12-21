#!/usr/bin/env bash
# Shared functions for scripts in this folder. Source this file; do not run it directly.
#
# Environment:
#   KUBE_CONTEXT  Optional kube context for kubectl and Helm (from shell or .env).
#   DRY_RUN       Set to 1 for client dry-run mode (still queries cluster API schema/releases).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

INFISICAL_SSOT="services/infra/infisical-happyhouse.yaml"

is_dry_run() {
  [ "${DRY_RUN:-0}" = "1" ]
}

# load_env: export variables from <repo-root>/.env when present.
load_env() {
  if [ -f "$REPO_ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "$REPO_ROOT/.env"
    set +a
  fi
}

# require_vars <name>...: fail if any named variable is unset or empty.
require_vars() {
  local name
  for name in "$@"; do
    if [ -z "${!name:-}" ]; then
      echo "ERROR: required variable ${name} is empty or unset (see .env.example)" >&2
      exit 1
    fi
  done
}

# global_var <key>: print a top-level scalar from global_vars.yml.
global_var() {
  awk -v key="$1" -F': *' '$1 == key {
    val = substr($0, index($0, ":") + 1)
    sub(/^ */, "", val); sub(/ *#.*/, "", val)
    gsub(/^["'"'"']|["'"'"']$/, "", val)
    print val; exit
  }' "$REPO_ROOT/global_vars.yml"
}

# kube <args>: run kubectl with KUBE_CONTEXT evaluated at call time.
kube() {
  local ctx_args=()
  if [ -n "${KUBE_CONTEXT:-}" ]; then
    ctx_args=(--context "$KUBE_CONTEXT")
  fi
  kubectl "${ctx_args[@]}" "$@"
}

# kube_apply <args>: run kubectl apply (client dry-run when DRY_RUN=1).
kube_apply() {
  if is_dry_run; then
    kube apply --dry-run=client "$@"
  else
    kube apply "$@"
  fi
}

# ensure_namespace <name>: create namespace if missing.
ensure_namespace() {
  kube create namespace "$1" --dry-run=client -o yaml | kube_apply -f -
}

# repo_name_for_url <url>: map known Helm repository URLs to short canonical names.
repo_name_for_url() {
  case "${1%/}" in
    https://charts.bitnami.com/bitnami) echo "bitnami" ;;
    https://prometheus-community.github.io/helm-charts) echo "prometheus-community" ;;
    https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts) echo "infisical-helm-charts" ;;
    https://traefik.github.io/charts) echo "traefik" ;;
    https://charts.crossplane.io/stable) echo "crossplane" ;;
    *) printf '%s' "${1#*://}" | tr -c 'A-Za-z0-9' '-' | sed 's/-*$//' ;;
  esac
}

# add_chart_repos <chart-dir>: register and refresh remote Helm repos listed in Chart.yaml.
add_chart_repos() {
  local chart_dir="$1" url name
  while read -r url; do
    [ -n "$url" ] || continue
    name="$(repo_name_for_url "$url")"
    helm repo add --force-update "$name" "$url" >/dev/null
  done < <(sed -n 's/^ *repository: *"\{0,1\}\(https\{0,1\}:[^"]*\)"\{0,1\} *$/\1/p' "$chart_dir/Chart.yaml" | sort -u)
}

# ensure_deps <chart-dir>: build Helm chart dependencies when missing or local file://.
ensure_deps() {
  local chart_dir="$1"
  if ! grep -q '^dependencies:' "$chart_dir/Chart.yaml" 2>/dev/null; then
    return 0
  fi
  if grep -q 'file://' "$chart_dir/Chart.yaml" || ! compgen -G "${chart_dir}/charts/*.tgz" >/dev/null; then
    add_chart_repos "$chart_dir"
    helm dependency build "$chart_dir" >/dev/null
  fi
}

# local_values <release> [infisical]: populate LOCAL_VALUES with -f flags from local/.
LOCAL_VALUES=()
local_values() {
  local release="$1" mode="${2:-}"
  LOCAL_VALUES=()
  if [ "$mode" = "infisical" ]; then
    LOCAL_VALUES+=(-f "$REPO_ROOT/$INFISICAL_SSOT")
    if [ -f "$REPO_ROOT/local/infisical.yaml" ]; then
      LOCAL_VALUES+=(-f "$REPO_ROOT/local/infisical.yaml")
    fi
  fi
  if [ -f "$REPO_ROOT/local/${release}.values.yaml" ]; then
    LOCAL_VALUES+=(-f "$REPO_ROOT/local/${release}.values.yaml")
  fi
}

# helm_release <release> <namespace> <chart> [helm arguments...]
# Appends LOCAL_VALUES (-f local/...) after caller -f files so local/ overrides defaults.
# Note: explicit --set flags always override -f files in Helm; prefer -f files in callers.
# Set HELM_INFISICAL=1 for charts reading infisical.projectId; HELM_WAIT=1 to add --wait.
helm_release() {
  local release="$1" namespace="$2" chart="$3"
  shift 3
  local mode="" ctx_args=() wait_args=()
  if [ "${HELM_INFISICAL:-0}" = "1" ]; then
    mode="infisical"
  fi
  if [ -n "${KUBE_CONTEXT:-}" ]; then
    ctx_args=(--kube-context "$KUBE_CONTEXT")
  fi
  local_values "$release" "$mode"
  if [ -d "$REPO_ROOT/$chart" ]; then
    ensure_deps "$REPO_ROOT/$chart"
    chart="$REPO_ROOT/$chart"
  fi
  if is_dry_run; then
    helm upgrade --install "$release" "$chart" "${ctx_args[@]}" -n "$namespace" \
      "$@" "${LOCAL_VALUES[@]}" --dry-run=client --hide-secret >/dev/null
    echo "dry run ok: ${namespace}/${release}"
  else
    if [ "${HELM_WAIT:-0}" = "1" ]; then
      wait_args=(--wait --timeout 5m)
    fi
    helm upgrade --install "$release" "$chart" "${ctx_args[@]}" -n "$namespace" \
      "$@" "${LOCAL_VALUES[@]}" --force-conflicts "${wait_args[@]}"
  fi
}

# helm_release_present <release> <namespace>: return 0 when a deployed Helm
# release exists, 1 when it does not, and 2 when the list fails.
# `helm list` without --all lists only deployed releases, so a release
# uninstalled with --keep-history (status "uninstalled") is reported absent.
# Do not add --all: it would list that release and make the later uninstall fail.
helm_release_present() {
  local release="$1" namespace="$2" out ctx_args=()
  if [ -n "${KUBE_CONTEXT:-}" ]; then
    ctx_args=(--kube-context "$KUBE_CONTEXT")
  fi
  if out="$(helm list -n "$namespace" "${ctx_args[@]}" --filter "^${release}\$" -q)"; then
    if [ -n "$out" ]; then
      return 0
    fi
    return 1
  fi
  echo "WARNING: helm list -n ${namespace} failed" >&2
  return 2
}

# helm_uninstall_if_present <release> <namespace>: uninstall a deployed Helm
# release when it is present. Absence is success. A list failure is fatal.
# In DRY_RUN=1 mode print the planned action and never uninstall.
helm_uninstall_if_present() {
  local release="$1" namespace="$2" ctx_args=() present=0
  if [ -n "${KUBE_CONTEXT:-}" ]; then
    ctx_args=(--kube-context "$KUBE_CONTEXT")
  fi
  helm_release_present "$release" "$namespace" || present=$?
  if [ "$present" = "1" ]; then
    return 0
  fi
  if [ "$present" = "2" ]; then
    echo "ERROR: helm list failed; cannot uninstall ${namespace}/${release}" >&2
    exit 1
  fi
  if is_dry_run; then
    echo "dry run: would uninstall ${namespace}/${release}"
    return 0
  fi
  helm uninstall "$release" -n "$namespace" "${ctx_args[@]}"
}
