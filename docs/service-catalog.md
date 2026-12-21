# Service catalog

Central reference for live releases, pinned chart versions, cluster components, and workstation tool versions (cluster inventory date: `2026-12-07`).

## Live releases

| Release | Namespace | Source | Upstream chart / version | App version | Host (`example.com`) | Storage | Secrets | Script |
|---|---|---|---|---|---|---|---|---|
| `init-meta` | `default` | [`services/infra/init-meta`](../services/infra/init-meta) | `nfs-csi` `0.1.0`, `nfs-storage` `0.1.0` | `-` | - | Static `media-pv`; `nfs-appdata-csi` class; `infra-redis-pvc` | None | [`deploy-platform.sh`](../scripts/deploy-platform.sh) |
| `csi-driver-nfs` | `kube-system` | [`services/infra/nfs-csi`](../services/infra/nfs-csi) | `csi-driver-nfs` (`4.13.2` live, unpinned) | `4.13.2` | - | Driver for `nfs-appdata-csi` | None | K3s Helm controller |
| `traefik` | `traefik` | [`services/infra/traefik`](../services/infra/traefik) | `traefik/traefik` `39.0.8` | `v3.6.13` | `traefik-dash.example.com` (LB `10.0.3.22`) | None | None | [`deploy-platform.sh`](../scripts/deploy-platform.sh) |
| `monitoring` | `monitoring` | [`services/infra/monitoring`](../services/infra/monitoring) | `kube-prometheus-stack` `82.18.0` | `-` | `grafana.example.com` | `local-path`: Prometheus 10Gi, Alertmanager 1Gi, Grafana 2Gi | Chart-generated `monitoring-grafana` | [`deploy-platform.sh`](../scripts/deploy-platform.sh) |
| `redis` | `infra` | [`services/infra/redis`](../services/infra/redis) | `bitnami/redis` `25.3.11` | `-` | - | `infra-redis-pvc` (5Gi) | `sec0-infra-redis` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `postgresql` | `infra` | [`services/infra/postgresql`](../services/infra/postgresql) | `bitnami/postgresql` `18.6.7` | `-` | LB `10.0.3.23:5432` | `local-path` 20Gi; `nfs-appdata-csi` 10Gi backups | `sec0-infra-pg` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `infisical` | `infisical` | [`services/infisical/vault`](../services/infisical/vault) | `infisical` `0.4.2` | `-` | `vault.example.com` | External PG + Redis | `sec0-infisical-keys` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `infisical-operator` | `infisical` | [`services/infisical/operator`](../services/infisical/operator) | `secrets-operator` `0.10.29` | `1.0.0` | - | None | `infisical-auth-token` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `crossplane` | `infra` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) | `crossplane/crossplane` `2.3.1` | `2.3.1` | - | None | None | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `postgresql-operator` | `infra` | [`services/infra/postgresql-operator`](../services/infra/postgresql-operator) | Own templates | `1.0.0` | - | None | `sec0-infra-pg`, `infisical-auth-token` | [`deploy-core-data.sh`](../scripts/deploy-core-data.sh) |
| `jellyarr` | `media` | [`services/apps/jellyarr`](../services/apps/jellyarr) | Own templates | `1.0.0` | `{sonarr,radarr,prowlarr,bazarr,jellyseerr,qbittorrent}.example.com` | Static NFS `/media` & `/Tank`; `nfs-appdata-csi`; `local-path` SQLite | None | [`deploy-apps.sh`](../scripts/deploy-apps.sh) |
| `actual-budget` | `default` | [`services/apps/actual-budget`](../services/apps/actual-budget) | Own templates | `latest` | `budget.example.com`, `budget-api.example.com` | `local-path` 2Gi | Infisical -> `actual-budget-api-secret` | [`deploy-apps.sh`](../scripts/deploy-apps.sh) |
| `n8n` | `n8n` | [`services/apps/n8n`](../services/apps/n8n) | Own templates | `3.5.5` | `n8n.example.com` | External PG; `nfs-appdata-csi` 5Gi | Infisical -> `n8n-db-secret`, `n8n-app-secret`, `n8n-sandbox-secret` | [`deploy-apps.sh`](../scripts/deploy-apps.sh) |
| `monobank-parser` | `n8n` | [`services/apps/monobank-parser`](../services/apps/monobank-parser) | Own templates | `0.1.0` | - (`ClusterIP` `monobank-parser:8000`) | None | None | [`deploy-apps.sh`](../scripts/deploy-apps.sh) |
| `kredobank-parser` | `n8n` | [`services/apps/kredobank-parser`](../services/apps/kredobank-parser) | Own templates | `0.2.0` | - (`ClusterIP` `kredobank-parser:8000`) | None | None | [`deploy-apps.sh`](../scripts/deploy-apps.sh) |

### Chart versions

The Firefly III chart is available for deployment. It is not listed as a live release. Its image tag and digest are pinned in [values](../services/apps/firefly-iii/values.yaml).

| Chart folder | Chart version | Dependency | Dependency version |
|---|---|---|---|
| [services/apps/actual-budget](../services/apps/actual-budget) | 0.1.0 | - | - |
| [services/apps/firefly-iii](../services/apps/firefly-iii) | 0.1.0 | - | - |
| [services/apps/jellyarr](../services/apps/jellyarr) | 1.0.0 | - | - |
| [services/apps/n8n](../services/apps/n8n) | 0.1.0 | - | - |
| [services/apps/monobank-parser](../services/apps/monobank-parser) | 0.1.0 | - | - |
| [services/apps/kredobank-parser](../services/apps/kredobank-parser) | 0.1.0 | - | - |
| [services/infisical/operator](../services/infisical/operator) | 1.0.0 | secrets-operator | 0.10.29 |
| [services/infisical/vault](../services/infisical/vault) | 0.1.0 | infisical | 0.4.2 |
| [services/infra/init-meta](../services/infra/init-meta) | 1.0.0 | nfs-csi | 0.1.0 |
| [services/infra/init-meta](../services/infra/init-meta) | 1.0.0 | nfs-storage | 0.1.0 |
| [services/infra/monitoring](../services/infra/monitoring) | 0.1.0 | kube-prometheus-stack | 82.18.0 |
| [services/infra/nfs-csi](../services/infra/nfs-csi) | 0.1.0 | - | - |
| [services/infra/nfs-storage](../services/infra/nfs-storage) | 0.1.0 | - | - |
| [services/infra/postgresql](../services/infra/postgresql) | 0.1.0 | postgresql | 18.6.7 |
| [services/infra/postgresql-operator](../services/infra/postgresql-operator) | 0.1.0 | - | - |
| [services/infra/redis](../services/infra/redis) | 0.1.0 | redis | 25.3.11 |
| [services/infra/traefik](../services/infra/traefik) | - | traefik/traefik | 39.0.8 |

## Infrastructure and image versions

| Component | Version / Tag | Source |
|---|---|---|
| K3s | `v1.35.2+k3s1` | [`global_vars.yml`](../global_vars.yml) (`k3s.version`) |
| kube-vip | `v0.7.2` (`ghcr.io/kube-vip/kube-vip`) | [`global_vars.yml`](../global_vars.yml) (`versions.kube_vip`) |
| Crossplane `provider-sql` | `xpkg.upbound.io/crossplane-contrib/provider-sql:v0.9.0` | [`provider-sql.yaml`](../services/infra/postgresql-operator/files/provider-sql.yaml) |
| Terraform `bpg/proxmox` | `~> 0.84` (`0.84.1` locked) | [`terraform/live/`](../terraform/README.md) |
| Terraform `hashicorp/local` | `~> 2.5` (`2.7.0` locked in `k3s`) | [`terraform/live/k3s/main.tf`](../terraform/live/k3s/main.tf) |
| Base VM cloud image | Debian 12 `genericcloud` (`bookworm/latest`) | [`create-k3s-template.sh`](../terraform/scripts/create-k3s-template.sh) |
| PostgreSQL + backup image | `registry-1.docker.io/bitnami/postgresql@sha256:7651d7f2...` | [`postgresql/values.yaml`](../services/infra/postgresql/values.yaml), [`backup-cronjob.yaml`](../services/infra/postgresql/templates/backup-cronjob.yaml) |
| `jellyarr` images | `lscr.io/linuxserver/{sonarr,radarr,prowlarr,bazarr,qbittorrent}:latest`, `fallenbagel/jellyseerr:latest`, `busybox:latest` | [`jellyarr/values.yaml`](../services/apps/jellyarr/values.yaml) |
| `actual-budget` images | `actualbudget/actual-server:latest`, `jhonderson/actual-http-api:latest` | [`actual-budget/values.yaml`](../services/apps/actual-budget/values.yaml) |
| `n8n` images | `docker.n8n.io/n8nio/n8n:3.5.5`, `ghcr.io/n8n-io/runners:3.5.5`, `ghcr.io/searxng/searxng@sha256:649ac027...`, `n8nio/n8n-sandbox-service-{api,runner-dind,sandbox}:1.18.1` | [`n8n/values.yaml`](../services/apps/n8n/values.yaml) |
| `monobank-parser` image | `ghcr.io/example/monobank-parser-api:0.1.0` (digest pin optional) | [`monobank-parser/values.yaml`](../services/apps/monobank-parser/values.yaml) |
| `kredobank-parser` image | `ghcr.io/example/kredobank-parser-api:0.2.0` (digest pin optional) | [`kredobank-parser/values.yaml`](../services/apps/kredobank-parser/values.yaml) |

## Nodes

| Node | Role | K3s | vCPU | Memory | IP | OS / Runtime |
|---|---|---|---|---|---|---|
| `k3s-server-1` | Control plane + workloads | `v1.35.2+k3s1` | 2 | 3.8 GiB (4096 MB fixed) | `10.0.3.21` | Debian 12 / `containerd://2.1.5-k3s1` |
| `k3s-agent-1` | Worker | `v1.35.2+k3s1` | 2 | 6.8 GiB (7168 MB fixed) | `10.0.3.31` | Debian 12 / `containerd://2.1.5-k3s1` |

## Workstation tools

| Tool | Version |
|---|---|
| Terraform | `v1.16.2` |
| Helm | `v4.3.0` |
| kubectl (client) | `v1.35.2` |
| Ansible | `core 2.16.3` |
| Python | `3.13.11` |
| Infisical CLI | `0.38.0` |
