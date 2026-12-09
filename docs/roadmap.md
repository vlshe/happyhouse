# Roadmap

Known limitations of the current home-lab setup and planned improvements. See the [service catalog](service-catalog.md) for component versions and inventory date.

## Known gaps

### Workloads and pinning

| Gap | Detail | Evidence |
|---|---|---|
| Unpinned image tags | `actual-budget` and `jellyarr` use `:latest` tags; `infisical` uses its upstream chart default image tag; `create-k3s-template.sh` pulls `bookworm/latest` | [`actual-budget/values.yaml`](../services/apps/actual-budget/values.yaml), [`jellyarr/values.yaml`](../services/apps/jellyarr/values.yaml), [`vault/values.yaml`](../services/infisical/vault/values.yaml), [`create-k3s-template.sh`](../terraform/scripts/create-k3s-template.sh) |
| Unpinned `csi-driver-nfs` chart | The K3s `HelmChart` CR points to `master` without a `version` field | [`nfs-csi.yaml`](../services/infra/nfs-csi/templates/nfs-csi.yaml) |
| Missing probes and resource limits | `actual-budget`, `jellyarr`, `monitoring`, and the PostgreSQL backup CronJob omit probes and/or container resource requests/limits | [`services/apps/`](../services/apps), [`monitoring/values.yaml`](../services/infra/monitoring/values.yaml), [`backup-cronjob.yaml`](../services/infra/postgresql/templates/backup-cronjob.yaml) |

### Availability, state drift, and operations

| Gap | Detail | Evidence |
|---|---|---|
| Single control-plane node | No control-plane HA due to the 16 GB Proxmox RAM cap | [`.specify/memory/constitution.md`](../.specify/memory/constitution.md) |
| Untested clean-host bootstrap and DB restore | Deploy scripts are dry-run verified against the existing cluster; full bare-Proxmox bootstrap, K3s upgrades, Secret Zero rotation, and PostgreSQL restore lack test runbooks | [`scripts/README.md`](../scripts/README.md), [`backup-cronjob.yaml`](../services/infra/postgresql/templates/backup-cronjob.yaml) |
| Live cluster drift items | On the 2026-12-07 inventory: `infra-redis-pvc` was still bound to static NFS (`infra-redis-pv`) instead of `local-path`; `monitoring` workloads were scaled to 0; `actual-budget` lacked its `InfisicalSecret` after operator reinstall and `actual-budget-api` needed `ACTUAL_SERVER_PASSWORD` in Infisical; `default/media-pvc` and `default/test-nfs-pvc` were unused | [`nfs-infra-redis-volume.yaml`](../services/infra/nfs-storage/templates/nfs-infra-redis-volume.yaml), [`nfs-media-volume.yaml`](../services/infra/nfs-storage/templates/nfs-media-volume.yaml) |
| Edge proxy outside IaC | The Traefik LXC (`10.0.2.10`), router DNS, and gateway rules are managed outside Terraform | [Networking and storage](networking-and-storage.md) |
| Partial address SSOT | Several chart values and inventory files hardcode `10.0.x.x` IPs instead of templating from `global_vars.yml`; legacy `metallb.universe.tf` annotations remain on two Services | [Configuration](configuration.md#hardcoded-addresses-outside-global_varsyml) |

### Security (private-LAN trade-offs)

| Gap | Detail | Evidence |
|---|---|---|
| Generated Grafana password & open Traefik dashboard | `monitoring` sets no `admin.existingSecret`; `traefik` dashboard route has no auth middleware | [`monitoring/values.yaml`](../services/infra/monitoring/values.yaml), [`traefik/values.yaml`](../services/infra/traefik/values.yaml) |
| Plain HTTP inside LAN/cluster | TLS ends at `10.0.2.10`; Edge -> K3s HTTP and Crossplane -> PostgreSQL (`sslMode: disable`) are unencrypted; PostgreSQL trusts local Unix sockets | [`traefik/values.yaml`](../services/infra/traefik/values.yaml), [`postgresql/values.yaml`](../services/infra/postgresql/values.yaml), [`provisioning-01-providerconfig.yaml`](../services/infra/postgresql-operator/templates/provisioning-01-providerconfig.yaml) |
| Lab TLS & SSH defaults | `proxmox_tls_insecure = true`, `curl -k` in SDN apply, `host_key_checking = False` in `ansible.cfg`, and broad `10.0.0.0/16` Proxmox firewall rule | [`sdn.tf`](../terraform/live/core-infra/sdn.tf), [`firewall.tf`](../terraform/live/core-infra/firewall.tf), [`ansible.cfg`](../ansible/k3s-ansible/ansible.cfg) |

## Planned work

- Proxmox hardening: dedicated VM storage pool, Terraform-managed IAM role/token, trusted Proxmox API TLS certificate, tighter API firewall rules, and Proxmox VM backup jobs.
- Workload hardening: digest/version pinning, probes, resource limits, Grafana Secret Zero/Infisical integration, and removal of unused PVCs in `default`.
- Deferred services: NATS JetStream, `monofetch` configuration and deployment, and a least-privilege maintenance pod.
