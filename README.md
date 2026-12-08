# happyhouse

Infrastructure as code for a home lab on a single Proxmox VE host.
Terraform provisions the VLAN network and the VMs. Ansible installs a two-node K3s cluster. Helm charts and shell scripts deploy storage, ingress, secrets, databases, monitoring, and applications.

## System context

```mermaid
flowchart LR
    client["Client on LAN"]
    nas["NAS (OMV)<br>NFS exports, 10.0.2.99"]

    subgraph pve["Proxmox host (10.0.2.3)"]
        edge["Edge proxy<br>Traefik LXC, 10.0.2.10<br>terminates TLS"]
        subgraph vlan["K3s VMs, VLAN 30, 10.0.3.0/24"]
            ingress["Cluster ingress<br>Traefik, 10.0.3.22"]
            server["k3s-server-1<br>control plane, 10.0.3.21"]
            agent["k3s-agent-1<br>workloads, 10.0.3.31"]
        end
    end

    client -- "HTTPS" --> edge
    edge -- "HTTP" --> ingress
    ingress --> server
    ingress --> agent
    server -- "NFS" --> nas
    agent -- "NFS" --> nas
```

## Stack

| Layer | Tool | Purpose |
|---|---|---|
| Hypervisor | Proxmox VE | Runs the K3s node VMs, the SDN network, and the Traefik edge proxy LXC |
| Provisioning | Terraform (`bpg/proxmox`) | Creates the VLAN 30 SDN, firewall rules, VM template, and node VMs |
| Cluster | Ansible (`k3s-ansible`), K3s, kube-vip | Installs Kubernetes and announces the API and LoadBalancer VIPs |
| Storage | `local-path`, NFS CSI driver | Node SSD for databases and SQLite; NAS NFS shares for configs and media |
| Ingress | Traefik (two tiers) | Edge proxy LXC terminates TLS; cluster ingress routes HTTP to pods |
| Secrets | Infisical, Infisical operator | Syncs application secrets into Kubernetes Secrets |
| Data | PostgreSQL, Redis, Crossplane `provider-sql` | Shared data tier with declarative database tenants |
| Monitoring | `kube-prometheus-stack` | Prometheus, Grafana, Alertmanager, and exporters |
| Applications | Helm charts in `services/apps/` | Media automation stack (`jellyarr`) and Actual Budget |

See the [service catalog](docs/service-catalog.md) for all component and chart versions.

## Repository map

| Path | Content |
|---|---|
| [`global_vars.yml`](global_vars.yml) | Single source of truth for addresses, NFS shares, K3s version, and kube-vip version |
| [`terraform/`](terraform/README.md) | Stacks `live/core-infra` and `live/k3s`, module `modules/proxmox_vm`, bootstrap scripts |
| [`ansible/`](ansible/README.md) | Vendored `k3s-ansible` roles/playbooks and cluster maintenance playbooks |
| [`services/`](services/README.md) | Helm charts and Secret Zero templates (`infra/`, `infisical/`, `apps/`) |
| [`scripts/`](scripts/README.md) | Ordered deploy path, shared library, and documentation check |
| [`local/`](local/README.md) | Environment override examples (`*.example.yaml`) for real domains and IDs |
| [`docs/`](docs/README.md) | Architecture, networking/storage, secrets, deployment, operations, catalog, ADRs |
| [`specs/`](specs/README.md) | Workspace for active Spec Kit features (`.specify/` and `.agents/skills/`) |

## Start here

- **Understand the design:** read [Architecture](docs/architecture.md), [Networking and storage](docs/networking-and-storage.md), [Secrets](docs/secrets.md), and the [ADRs](docs/adr/README.md).
- **Deploy to your own lab:** follow [Deployment](docs/deployment.md) and [Configuration](docs/configuration.md).
- **Operate or extend the cluster:** see [Operations and troubleshooting](docs/operations.md) and the [Roadmap](docs/roadmap.md).

## License

Owner code uses the [MIT license](LICENSE).
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) documents vendored third-party material.
[SECURITY.md](SECURITY.md) describes secret handling and vulnerability reporting.
