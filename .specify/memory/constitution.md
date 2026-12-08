# happyhouse Constitution

## Core Principles

### 1. Network and Security Architecture

- Deploy general homelab hosts on VLAN 4 (`10.0.2.0/24`).
- Deploy all K3s nodes and cluster LoadBalancer VIPs on VLAN 30 (`10.0.3.0/24`). Do not assign cross-subnet node addresses.
- Terminate external TLS at the Traefik edge proxy LXC (`10.0.2.10`) on the Proxmox host. Never expose hypervisor or backup UI ports (`8006`, `8007`) through external ingress.

### 2. Hardware and Storage Constraints

- The Proxmox host (`pve`) has a 12 GB RAM ceiling. Do not add standalone VMs; deploy workloads to the K3s cluster or lightweight LXC containers.
- On the NAS (`10.0.2.99`), reserve the 8 TB cold backup drive (`/export/cold_backup`) strictly for cold backups. Never mount it for active writes, logs, databases, or downloads.
- Place active bulk shares (`/media`, `/Tank`) on the 6 TB data drive, dynamic app configs (`/appdata`, class `nfs-appdata-csi`) on NAS NVMe storage, and latency- or lock-sensitive databases (PostgreSQL, Redis, SQLite) on node-local SSD (`local-path`).

### 3. Infrastructure and Secrets Directives

- Manage Proxmox SDN, firewall rules, VM templates, and VMs with Terraform (`bpg/proxmox`) in `terraform/`.
- Provision K3s and kube-vip with Ansible in `ansible/k3s-ansible/`.
- Deploy cluster workloads with Helm charts in `services/` and ordered scripts in `scripts/`.
- Never commit secrets, Terraform state, real domains, or real Infisical project IDs. Keep bootstrap root credentials in `.env` (applied via `scripts/deploy-sec0.sh`), runtime secrets in Infisical synced by the Infisical Secrets Operator (`InfisicalSecret`), and environment-specific hostnames/IDs in `local/`.

### 4. Verification and Workflow Rules

- Use Spec Kit (`specs/NNN-name/`) for multi-step infrastructure features and record lasting architectural trade-offs in `docs/adr/`.
- Verify changes with `.pre-commit-config.yaml`, `scripts/check-docs.sh`, `terraform validate`, `helm lint`, `ansible-playbook --syntax-check`, and `bash -n` before completion.
- If connectivity to the Proxmox host, NAS, or K3s API fails and does not recover within a short timeout, abort cluster operations and report the failure.

## Governance

Amendments to this constitution require explicit owner approval and matching updates to `AGENTS.md`. This constitution takes priority over other project practices.

**Version**: 2.0.0 | **Ratified**: 2026-05-18 | **Last Amended**: 2026-12-08
