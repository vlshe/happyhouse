#!/bin/bash
# ==============================================================================
# Script: create-k3s-template.sh
# Purpose: Automate Debian 12 Minimal Cloud-Init Template for K3s
# Target: Proxmox 9.1.1 (Node 1)
# VM ID: 9001
# ==============================================================================

set -e

# --- Configuration ---
VM_ID=9001
VM_NAME="debian-12-cloudinit"
STORAGE="local-lvm"
BRIDGE="vmbr0"
WORKING_DIR="/home"
IMAGE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-amd64.qcow2"
IMAGE_FILE="debian-12-generic-amd64.qcow2"

# # --- Infrastructure Check ---
# if [ ! -d "$WORKING_DIR" ]; then
#     echo "Error: Working directory $WORKING_DIR not found. Ensure external-ssd is mounted."
#     exit 1
# fi

cd "$WORKING_DIR"

# --- Dependency Check ---
if ! command -v qm >/dev/null 2>&1; then
    echo "Error: 'qm' command not found. This script must run on Proxmox host."
    exit 1
fi

if ! command -v virt-customize >/dev/null 2>&1; then
    echo "Warning: 'virt-customize' not found. Installing libguestfs-tools automatically..."
    apt-get update && apt-get install -y libguestfs-tools
fi

# --- Main Workflow ---

# Terraform handles idempotency via file sha256 triggers, so if this script is executed,
# it means the template MUST be rebuilt.

echo "1. Downloading latest Debian 12 Cloud Image..."
wget -qN "$IMAGE_URL"

echo "2. Customizing image (injecting packages)..."
virt-customize -a "$IMAGE_FILE" \
    --install qemu-guest-agent,curl,nfs-common,python3,python3-apt,sudo \
    --run-command "echo 'net.ipv6.conf.all.disable_ipv6 = 1' > /etc/sysctl.d/99-disable-ipv6.conf" \
    --run-command "echo 'net.ipv6.conf.default.disable_ipv6 = 1' >> /etc/sysctl.d/99-disable-ipv6.conf" \
    --run-command "echo 'net.ipv6.conf.lo.disable_ipv6 = 1' >> /etc/sysctl.d/99-disable-ipv6.conf" \
    --run-command "rm -f /etc/machine-id /var/lib/dbus/machine-id && touch /etc/machine-id" \
    --run-command "echo 'Sourcing K3s prerequisites complete'"

echo "3. Cleaning up existing VM $VM_ID..."
qm destroy $VM_ID --purge || true

echo "4. Creating new VM $VM_ID..."
qm create $VM_ID --name "$VM_NAME" --net0 virtio,bridge="$BRIDGE"

echo "5. Importing disk to $STORAGE..."
qm importdisk $VM_ID "$IMAGE_FILE" "$STORAGE" --format qcow2 2>&1 | tee /tmp/importdisk.log
DISK_VOLID=$(grep -oE "$STORAGE:[^ ,'\"]+" /tmp/importdisk.log | head -1)

if [ -z "$DISK_VOLID" ]; then
    DISK_VOLID="$STORAGE:$VM_ID/vm-$VM_ID-disk-0.qcow2"
    echo "Warning: Could not parse volume ID from output, using convention: $DISK_VOLID"
fi

echo "6. Configuring VM hardware with disk: $DISK_VOLID..."
qm set $VM_ID --scsihw virtio-scsi-single --scsi0 "$DISK_VOLID",iothread=1,ssd=1
qm set $VM_ID --ide2 "$STORAGE":cloudinit
qm set $VM_ID --boot c --bootdisk scsi0
qm set $VM_ID --serial0 socket --vga serial0
qm set $VM_ID --agent enabled=1
qm set $VM_ID --cpu kvm64 --cores 2 --memory 2048

echo "7. Converting to template..."
qm template $VM_ID

echo "DONE: Template $VM_ID ($VM_NAME) created successfully."
