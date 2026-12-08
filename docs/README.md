# Documentation

Index for the `happyhouse` home-lab infrastructure repository.

## Pages in `docs/`

| Document | Content |
|---|---|
| [Architecture](architecture.md) | Hardware, node sizing, layer and namespace topology, provisioning pipeline, platform services |
| [Networking and storage](networking-and-storage.md) | VLANs, Proxmox SDN, kube-vip, two-tier Traefik ingress, `local-path` vs NFS storage, backups |
| [Secrets](secrets.md) | Bootstrap cycle, Secret Zero phases A and B, Infisical operator sync, secret boundaries |
| [Deployment](deployment.md) | Prerequisites, values-to-change checklist, and the 5-step bootstrap walkthrough |
| [Operations and troubleshooting](operations.md) | Day-2 runbooks (reboot, disk/CPU/RAM scaling, new services, destroy) and troubleshooting |
| [Service catalog](service-catalog.md) | Live Helm releases, pinned chart and tool versions, image tags, and node specs |
| [Configuration](configuration.md) | Reference tables for `global_vars.yml`, `.env`, Terraform variables, and `local/` overrides |
| [Roadmap](roadmap.md) | Known architectural, operational, and security gaps plus planned work |
| [ADRs](adr/README.md) | Architecture Decision Records ([0001](adr/0001-proxmox-sdn-and-vm-provisioning.md), [0002](adr/0002-secret-zero.md), [0003](adr/0003-media-stack-chart-and-storage.md)) |

## Component READMEs

- [Repository root](../README.md)
- [Terraform](../terraform/README.md)
- [Ansible](../ansible/README.md) and [vendored `k3s-ansible`](../ansible/k3s-ansible/README.md)
- [Services](../services/README.md)
- [Scripts](../scripts/README.md)
- [Local overrides](../local/README.md)
- [Specs](../specs/README.md)

## Conventions

- **Placeholders:** `example.com` stands in for the real domain; `00000000-0000-0000-0000-000000000000` stands in for the Infisical project ID.
- **Private addresses:** RFC1918 addresses (`10.0.2.x`, `10.0.3.x`) are the real lab addresses.
- **Versions:** Component, chart, and tool versions are centralized in the [service catalog](service-catalog.md).
