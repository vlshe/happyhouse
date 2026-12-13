# Architecture

## Hardware and topology

One Proxmox VE host (`pve`, 16 GB RAM ceiling) runs the two-node K3s cluster and the Traefik edge proxy LXC.
An OpenMediaVault NAS (`omv`) provides NFS storage on VLAN 4.

| Host | Role | VLAN / IP | Sizing |
|---|---|---|---|
| `pve` | Proxmox VE hypervisor | VLAN 4, `10.0.2.3` | 16 GB RAM ceiling |
| Edge proxy | Traefik LXC on `pve` (outside Terraform/K3s) | VLAN 4, `10.0.2.10` | Terminates public/LAN TLS |
| `omv` | OpenMediaVault NAS (`/appdata` NVMe; `/media`, `/Tank` HDD) | VLAN 4, `10.0.2.99` | NFSv4.1 server |
| `k3s-server-1` | K3s control plane + workloads (VM 201) | VLAN 30, `10.0.3.21` | 2 vCPU, 4096 MB fixed (3.8 GiB reported, ballooning disabled), 32 GB disk |
| `k3s-agent-1` | K3s worker node (VM 200) | VLAN 30, `10.0.3.31` | 2 vCPU, 7168 MB fixed (6.8 GiB reported, ballooning disabled), 100 GB disk |

Because the hypervisor is capped at 16 GB RAM, the cluster runs a single control-plane node without HA.

## Layers, namespaces, and releases

```mermaid
flowchart TB
    subgraph apps["Applications"]
        JA["media: jellyarr (6 media apps)"]
        AB["default: actual-budget"]
        N8N["n8n: n8n + task-runner"]
    end
    subgraph data["Core data and secrets (Tier 0 + Tenants)"]
        INF["infisical: infisical + infisical-operator"]
        PG["infra: postgresql + redis"]
        XP["infra: crossplane + provider-sql + postgresql-operator"]
    end
    subgraph plat["Platform"]
        TR["traefik: traefik (10.0.3.22)"]
        MON["monitoring: kube-prometheus-stack"]
        STG["default / kube-system: init-meta + csi-driver-nfs"]
    end
    subgraph infra["Infrastructure (Proxmox + VLANs)"]
        K3S["K3s + kube-vip (API 10.0.3.20)"]
        SDN["Proxmox SDN (VLAN 30, k3snet) + VMs"]
        EDGE["Edge proxy LXC (VLAN 4, 10.0.2.10)"]
        NAS["NAS NFS (VLAN 4, 10.0.2.99)"]
    end

    EDGE --> TR
    TR --> JA & AB & N8N & INF & MON
    AB & N8N --> INF
    N8N --> PG
    INF --> PG
    XP --> PG & INF
    JA & N8N & PG --> STG --> NAS
    JA & AB & N8N & PG & MON --> K3S --> SDN
```

## Provisioning pipeline

[`global_vars.yml`](../global_vars.yml) acts as the single source of truth for network CIDRs, VIPs, NFS shares, and K3s/kube-vip versions.

```mermaid
flowchart LR
    GV["global_vars.yml"]
    ENV[".env + *.tfvars + local/*.yaml"]
    TF1["Terraform: live/core-infra<br>(SDN, firewall, VM template 9001)"]
    TF2["Terraform: live/k3s<br>(VMs 200-201)"]
    GEN["ansible/k3s-ansible/vars/<br>generated_vars.yml"]
    ANS["Ansible: playbooks/site.yml<br>(K3s + kube-vip)"]
    SH["scripts/deploy-*.sh<br>(Helm + Secret Zero)"]

    GV --> TF1 & TF2 & SH
    ENV --> TF1 & TF2 & SH
    TF1 --> TF2 --> GEN --> ANS --> SH
```

## Platform services summary

- **Shared PostgreSQL (`infra/postgresql`):** Bitnami PostgreSQL StatefulSet on `local-path` SSD, exposed internally and via LoadBalancer VIP `10.0.3.23:5432`, with a nightly `pg_dump` CronJob writing to NFS (`nfs-appdata-csi`).
- **Declarative DB tenants (`infra/postgresql-operator`):** Crossplane `provider-sql` provisions a PostgreSQL `Role`, `Database`, `Grant`, and `InfisicalSecret` per entry in `values.yaml` (currently `n8n`).
- **Shared Redis (`infra/redis`):** Bitnami Redis standalone instance backing Infisical caching/queues.
- **Infisical (`infisical/vault` + `infisical/operator`):** Self-hosted secret manager backed by shared PostgreSQL and Redis; the operator reconciles `InfisicalSecret` CRs into native Kubernetes `Secret` objects.
- **Monitoring (`infra/monitoring`):** `kube-prometheus-stack` (Prometheus, Alertmanager, Grafana at `grafana.example.com`, node-exporter, kube-state-metrics) with `local-path` persistence.

See the [service catalog](service-catalog.md) for exact versions and [`services/README.md`](../services/README.md) for chart conventions.
