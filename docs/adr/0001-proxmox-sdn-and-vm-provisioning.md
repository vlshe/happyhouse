# ADR 0001: Proxmox SDN and VM provisioning with Terraform

- **Status:** Accepted
- **Date:** 2026-03-17

## Context

The cluster runs two Debian cloud-init K3s VMs on VLAN 30 (`10.0.3.0/24`) atop one Proxmox VE host (`pve`). Replacing `telmate/proxmox` with `bpg/proxmox` enabled native SDN management, but initial bootstrap runs uncovered seven Proxmox/QEMU behaviors that required specific Terraform patterns.

## Decision

Split provisioning into two ordered stacks driven by [`global_vars.yml`](../../global_vars.yml) and [`scripts/bootstrap-cluster.sh`](../../scripts/bootstrap-cluster.sh):

1. [`terraform/live/core-infra/`](../../terraform/README.md): SDN VLAN zone `k3s`, VNet `k3snet`, subnet, SDN apply task, cluster firewall rules, and Debian cloud-init template `9001`.
2. [`terraform/live/k3s/`](../../terraform/README.md): Server and agent VMs via `terraform/modules/proxmox_vm`, plus `ansible/k3s-ansible/vars/generated_vars.yml`.

### 1. HTTP 595 and SSH agent fallback

- **Symptom:** `terraform plan` failed intermittently with `HTTP 595: Connection Refused` despite a valid API token.
- **Cause:** `bpg/proxmox` attempts SSH operations for disk/clone calls when an SSH agent is active on the workstation.
- **Fix:** Set `ssh { agent = false }` in `provider.tf` of both stacks so provider operations use the REST API exclusively (only `pve-images.tf` uses an explicit SSH `connection` block to upload `create-k3s-template.sh`).

### 2. Asynchronous SDN apply and UPID encoding

- **Symptom:** VMs failed at boot with `bridge 'k3snet' does not exist`.
- **Cause:** Creating SDN objects via API does not materialize the host Linux bridge until `PUT /api2/json/cluster/sdn` completes asynchronously; polling task status with unencoded `:` characters in the UPID returns `HTTP 404`.
- **Fix:** `terraform_data.sdn_apply` (`sdn.tf`) triggers `PUT /api2/json/cluster/sdn`, URL-encodes the UPID via `python3`, polls until status `OK`, and passes API credentials via `environment` variables rather than CLI arguments.

### 3. VNet ID vs zone ID bridge naming

- **Symptom:** Attaching VMs to bridge `k3s` (the SDN zone ID) failed because no Linux interface existed.
- **Cause:** Proxmox names the Linux bridge after the **VNet ID** (`k3snet`), not the zone ID (`k3s`).
- **Fix:** Both stacks read `network.vnet_id` (`k3snet`) from `global_vars.yml`.

### 4. QEMU exit code 1 (`iothread` and VNet VLAN tags)

- **Symptom:** Cloned VMs failed to start with `QEMU exited with code 1` or `vm vlans are not allowed on vnet k3snet`.
- **Cause:** `iothread = true` requires `virtio-scsi-single`, and Proxmox forbids per-NIC `vlan_id` tags when the VLAN tag (`30`) is already defined on the SDN VNet.
- **Fix:** `modules/proxmox_vm/main.tf` and `create-k3s-template.sh` configure `scsihw = virtio-scsi-single` with `iothread = true` and omit `vlan_id` on VM NICs.

### 5. VLAN routing vs SDN SNAT

- **Symptom:** Initial isolated SDN tests had no external connectivity (`Destination Host Unreachable`).
- **Fix:** Use a `vlan` SDN zone on `vmbr0` (`snat = false`) routed by the external VLAN 30 gateway (`10.0.3.1`), paired with explicit cluster firewall rules in `firewall.tf`.

### 6. Guest agent `HTTP 403` during apply

- **Symptom:** `terraform apply` hung waiting for VM IPs with `HTTP 403 Permission check failed (... VM.GuestAgent.Audit|VM.GuestAgent.Unrestricted)`.
- **Cause:** `bpg/proxmox` queries `qemu-guest-agent` for readiness, and built-in Proxmox VM roles omit guest-agent privileges.
- **Fix:** [`terraform/scripts/add-proxmox-user.sh`](../../terraform/scripts/add-proxmox-user.sh) grants `VM.GuestAgent.Audit`, `VM.GuestAgent.Unrestricted`, `SDN.Use`, and `SDN.Allocate`, while `create-k3s-template.sh` bakes `qemu-guest-agent` into template `9001`.

### 7. Automatic SDN re-apply via `triggers_replace`

- **Symptom:** Modifying SDN resources did not re-run `terraform_data.sdn_apply`.
- **Fix:** `triggers_replace` hashes the JSON encoding of the zone, VNet, and subnet so any SDN change automatically re-triggers `sdn_apply`.

## Consequences

- SDN creation, bridge activation, and template building run deterministically without Proxmox UI clicks.
- Requires `curl`, `python3`, and SSH root access (for template `9001`) on the workstation; Proxmox IAM user creation remains a one-time bootstrap script.
