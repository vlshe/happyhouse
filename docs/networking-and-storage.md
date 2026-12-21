# Networking and storage

## VLANs and addressing

| VLAN / Subnet | Purpose | Key addresses |
|---|---|---|
| VLAN 4 (`10.0.2.0/24`) | Main homelab LAN | `10.0.2.3` Proxmox (`pve`), `10.0.2.10` Edge proxy LXC, `10.0.2.99` NAS (`omv`) |
| VLAN 30 (`10.0.3.0/24`) | K3s SDN (`k3snet` on `vmbr0`) | `10.0.3.1` Gateway/DNS, `10.0.3.20` K3s API VIP, `10.0.3.21` `k3s-server-1`, `10.0.3.22` Traefik LB VIP, `10.0.3.23` PostgreSQL LB VIP, `10.0.3.31` `k3s-agent-1` |
| `10.42.0.0/16`, `10.43.0.0/16` | K3s pod and service CIDRs | Internal overlay |

### SDN, firewall, VIPs, and DNS

- **Proxmox SDN (`terraform/live/core-infra/sdn.tf`):** Creates VLAN zone `k3s` on `vmbr0`, VNet `k3snet` (tag `30`), and subnet `10.0.3.0/24` (`snat = false`; external router `10.0.3.1` routes between VLANs). `firewall.tf` allows traffic from `10.0.0.0/16` and within `10.0.3.0/24`. See [ADR 0001](adr/0001-proxmox-sdn-and-vm-provisioning.md).
- **kube-vip:** Installed as static DaemonSet `kube-vip-ds` in `kube-system` by the `k3s_server` Ansible role. Announces the control-plane VIP (`10.0.3.20`) and ARP LoadBalancer VIPs (`10.0.3.22`, `10.0.3.23`).
- **Node DNS:** The `prereq` Ansible role writes `/etc/rancher/k3s/resolv.conf` (`nameserver 10.0.3.1`, `options ndots:1`) without the host search domain so CoreDNS does not append `home.arpa` to external queries.

## Two-tier Traefik ingress

External HTTPS terminates at the Traefik edge proxy LXC (`10.0.2.10`), which forwards HTTP with the original `Host` header to the in-cluster Traefik LoadBalancer (`10.0.3.22:80`). Cluster Traefik trusts `X-Forwarded-*` headers from `10.0.2.10/32`, `10.0.3.0/24`, and `10.42.0.0/16` (`ports.web.forwardedHeaders.trustedIPs`). Cluster apps expose `Ingress` (`traefik` class) or `IngressRoute` (`web` entrypoint) resources without in-cluster TLS certificates.

```mermaid
sequenceDiagram
    participant C as Client
    participant E as Edge proxy LXC (10.0.2.10)
    participant T as Cluster Traefik (10.0.3.22)
    participant P as App Pod (VLAN 30)

    C->>E: HTTPS (TLS, *.example.com)
    Note over E: Terminates wildcard Let's Encrypt TLS
    E->>T: HTTP :80 (passHostHeader: true)
    Note over T: Matches Ingress / IngressRoute Host rule
    T->>P: HTTP to Service / Pod port
    P-->>C: Response via T and E
```

### Edge proxy catch-all configuration (on `10.0.2.10`)

Static `/etc/traefik/traefik.yml` redirects `:80` to `:443`, configures ACME DNS-01 (`letsencrypt`), and watches `/etc/traefik/conf.d`. Dynamic `/etc/traefik/conf.d/cluster.yml` forwards unmatched subdomains (`priority: 1`) to K3s:

```yaml
http:
  services:
    k3s-cluster:
      loadBalancer:
        servers:
          - url: "http://10.0.3.22:80"
        passHostHeader: true
  routers:
    k3s-catchall:
      rule: "HostRegexp(`^.+\\.example\\.com$`)"
      entryPoints: ["websecure"]
      priority: 1
      service: "k3s-cluster"
      tls:
        certResolver: "letsencrypt"
        domains:
          - main: "example.com"
            sans: ["*.example.com"]
```

## Storage architecture

Workloads split storage by IOPS and locking requirements (see [ADR 0003](adr/0003-media-stack-chart-and-storage.md)):

- **`local-path` (node SSD, `WaitForFirstConsumer`):** PostgreSQL primary data (`data-postgresql-0`, 20Gi), Prometheus (10Gi), Alertmanager (1Gi), Grafana (2Gi), Actual Budget (`actual-budget-server-data`, 2Gi), and SQLite config dirs for five `jellyarr` apps (`*-config-local-pvc`).
- **`nfs-appdata-csi` (dynamic NFSv4.1 on `10.0.2.99:/appdata`, `Delete` policy):** PostgreSQL backups (`postgresql-backups-pvc`, 10Gi), `n8n` binary data and community packages (`n8n-data`, 5Gi), and media app non-SQLite config/cover/backup subdirs (`*-config-pvc`).
- **Static NFS PVs (`Retain` policy):** Redis (`infra/infra-redis-pvc` -> `infra-redis-pv` on `10.0.2.99:/appdata`, `subDir: infra-redis`, 5Gi — planned `local-path` migration in [Roadmap](roadmap.md)), `media-pv-media-stack` (`10.0.2.99:/media`), and `downloads-pv-media-stack` (`10.0.2.99:/Tank`, mounted with `subPath: downloads`) in `media`. (`default/media-pvc` and `default/test-nfs-pvc` in `init-meta` are currently unused.)

```mermaid
flowchart LR
    subgraph workloads["Cluster workloads"]
        DB["PostgreSQL, Grafana, Actual Budget,<br>Jellyarr SQLite dirs"]
        CFG["PG backup CronJob,<br>Jellyarr covers/backups & qBittorrent config"]
        BULK["Sonarr, Radarr, Bazarr, qBittorrent<br>media & downloads"]
    end
    subgraph storage["Backing storage"]
        SSD["Node-local SSD<br>(StorageClass: local-path)"]
        NVME["NAS /appdata NVMe<br>(StorageClass: nfs-appdata-csi)"]
        HDD["NAS /media & /Tank HDD<br>(Static NFS PVs)"]
    end

    DB --> SSD
    CFG --> NVME
    BULK --> HDD
```

### PostgreSQL backups

CronJob `postgresql-nightly-backup` (`services/infra/postgresql/templates/backup-cronjob.yaml`) runs daily at `03:15` (`15 3 * * *`), writes `pg_dumpall --globals-only` and custom-format `pg_dump` files to `postgresql-backups-pvc` (`/appdata`), and prunes directories older than 14 days.
