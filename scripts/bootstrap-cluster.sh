#!/usr/bin/env bash
# Step 1 of the deploy path: create the network and the VMs with Terraform,
# then install K3s with Ansible.
# This script changes the Proxmox host and the nodes.
#
# Required: .env with the TF_VAR_* variables, the tfvars files, global_vars.yml.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"
load_env
require_vars TF_VAR_proxmox_api_token_id TF_VAR_proxmox_api_token_secret \
  TF_VAR_vm_password TF_VAR_ssh_public_key TF_VAR_k3s_token

echo "== Step 1.1: Terraform, core infrastructure (SDN, firewall, VM template) =="
terraform -chdir=terraform/live/core-infra init
terraform -chdir=terraform/live/core-infra apply -auto-approve

echo "== Step 1.2: Terraform, K3s nodes =="
terraform -chdir=terraform/live/k3s init
terraform -chdir=terraform/live/k3s apply -auto-approve

echo "== Step 1.3: Ansible, K3s installation =="
# Ansible reads ansible.cfg and inventory.yml from this working directory.
cd "$REPO_ROOT/ansible/k3s-ansible"
ansible-playbook -i inventory.yml playbooks/site.yml

echo "== Cluster bootstrap complete =="
