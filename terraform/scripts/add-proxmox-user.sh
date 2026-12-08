#!/usr/bin/env bash
# ----------------------------------------------------------------------------------
# Proxmox IaC bootstrap script.
# Purpose: create the Terraform role, user, and API token on the Proxmox host.
# Run it on the Proxmox host as root.
# Both stacks (live/core-infra and live/k3s) use the bpg/proxmox provider with this token.
# The role includes SDN.Use and SDN.Allocate, so that core-infra can manage the SDN zone and VNet.
#
# Usage: PROXMOX_PASS=<password> ./add-proxmox-user.sh [role-name] [user-name]
# ----------------------------------------------------------------------------------
set -euo pipefail

ROLE_NAME=${PROXMOX_ROLE:-${1:-"TerraformProv"}}
USER_NAME=${PROXMOX_USER:-${2:-"terraform-prov"}}
REALM="pve"
TOKEN_NAME="terraform-token"

if [ -z "${PROXMOX_PASS:-}" ]; then
    read -r -s -p "Enter password for new user $USER_NAME: " PROXMOX_PASS
    echo ""
fi

echo "--- Initializing Proxmox IaC Setup ---"

pveum role add "$ROLE_NAME" -privs "VM.Allocate,VM.Audit,VM.Clone,VM.Config.CDROM,VM.Config.Cloudinit,VM.Config.CPU,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.PowerMgmt,VM.Console,VM.GuestAgent.Audit,VM.GuestAgent.Unrestricted,Datastore.AllocateSpace,Datastore.Audit,Sys.Audit,Sys.Console,Sys.Modify,Pool.Allocate,SDN.Use,SDN.Allocate" 2>/dev/null || echo "Role $ROLE_NAME already exists."

pveum user add "$USER_NAME@$REALM" --password "$PROXMOX_PASS" 2>/dev/null || echo "User $USER_NAME already exists."

pveum acl modify / -user "$USER_NAME@$REALM" -role "$ROLE_NAME"

echo "--- GENERATING API TOKEN ---"
TOKEN_JSON=$(pveum user token add "$USER_NAME@$REALM" "$TOKEN_NAME" --privsep 0 --output-format json)

echo ""
echo "SUCCESS! Add the following to your .env or environment (TF_VAR_* for Terraform):"
echo "---------------------------------------------------------------"
echo "export TF_VAR_proxmox_api_token_id=\"$USER_NAME@$REALM!$TOKEN_NAME\""
echo "export TF_VAR_proxmox_api_token_secret=\"$(echo "$TOKEN_JSON" | python3 -c "import sys, json; print(json.load(sys.stdin)['value'])")\""
echo "---------------------------------------------------------------"
echo "(The two stacks, core-infra and k3s, use the same token.)"
