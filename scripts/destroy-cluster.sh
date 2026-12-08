#!/usr/bin/env bash
# Destroy the K3s VMs and the Proxmox SDN resources from local Terraform state.
# Requires .env, tfvars files, local terraform.tfstate files, and CONFIRM_DESTROY=yes.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

if [ "${CONFIRM_DESTROY:-}" != "yes" ]; then
  echo "ERROR: set CONFIRM_DESTROY=yes to destroy the cluster." >&2
  exit 1
fi

load_env
require_vars TF_VAR_proxmox_api_token_id TF_VAR_proxmox_api_token_secret \
  TF_VAR_vm_password TF_VAR_ssh_public_key TF_VAR_k3s_token

destroy_stack() {
  local stack="$1"
  terraform -chdir="terraform/live/${stack}" init
  if [ -z "$(terraform -chdir="terraform/live/${stack}" state list 2>/dev/null)" ]; then
    echo "WARN: terraform/live/${stack} has no resources in local state; check Proxmox UI for untracked objects." >&2
    return 0
  fi
  terraform -chdir="terraform/live/${stack}" destroy -auto-approve
}

echo "== Step 1: K3s nodes =="
destroy_stack k3s

echo "== Step 2: Core infrastructure =="
destroy_stack core-infra

echo "== Step 3: Local generated files =="
find terraform -name '*.tfstate.lock.info' -delete
rm -f ansible/k3s-ansible/vars/generated_vars.yml

echo "== Destroy complete =="
