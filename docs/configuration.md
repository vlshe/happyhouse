# Configuration

Reference for all configuration files and environment variables.

## `global_vars.yml`

Read directly by both Terraform stacks, `scripts/deploy-platform.sh`, and `scripts/destroy-cluster.sh`, and passed to Ansible via `ansible/k3s-ansible/vars/generated_vars.yml`.

| Key | Value | Consumers |
|---|---|---|
| `omv_ip` | `10.0.2.99` | `deploy-platform.sh` (`nfs-storage.server`), `k3s` hand-off |
| `nfs_appdata_share_path` | `/appdata` | `deploy-platform.sh` (`nfs-storage.appdata_share`), `k3s` hand-off |
| `nfs_media_share_path` | `/media` | `deploy-platform.sh` (`nfs-storage.media_share`, unused `default/media-pvc`) |
| `nfs_colddata_share_path` | `/Tank` | Reference value (consumed directly via `jellyarr/values.yaml`) |
| `cluster_name` | `happyhouse-k3s` | `k3s` hand-off |
| `network.vnet_id` | `k3snet` | `core-infra` SDN VNet, `k3s` VM bridge |
| `network.vlan_tag` | `30` | `core-infra` SDN VNet |
| `network.node_subnet` | `10.0.3.0/24` | `core-infra` SDN subnet and firewall |
| `network.gateway_ip` | `10.0.3.1` | `core-infra` SDN subnet, `k3s` VM gateway/subnet prefix |
| `network.pod_subnet`, `network.svc_subnet` | `10.42.0.0/16`, `10.43.0.0/16` | Reference K3s CIDRs |
| `network.kube_vip_ip`, `network.interface` | `10.0.3.20`, `eth0` | `k3s` hand-off -> `k3s_server` kube-vip manifest & API endpoint |
| `network.dns_servers`, `network.dns_domain` | `["10.0.3.1"]`, `home.arpa` | `k3s` cloud-init DNS |
| `k3s.version`, `versions.kube_vip` | See [service catalog](service-catalog.md) | `k3s` hand-off -> Ansible roles |

## .env variables

Defined in [`.env.example`](../.env.example); loaded from `<repo-root>/.env` (gitignored) by `scripts/lib.sh` (`load_env`).

| Name | Purpose | Consumer | Secret | Value in `.env.example` |
|---|---|---|---|---|
| `TF_VAR_proxmox_api_token_id` | Proxmox API token ID | Terraform `core-infra`, `k3s` | Yes | `<user>@pve!<token-name>` |
| `TF_VAR_proxmox_api_token_secret` | Proxmox API token secret | Terraform `core-infra`, `k3s` | Yes | Empty |
| `TF_VAR_vm_password` | Cloud-init password for `ciuser` | Terraform `k3s` | Yes | `your-vm-password` |
| `TF_VAR_ssh_public_key` | Cloud-init SSH public key(s) | Terraform `k3s` | No | `ssh-ed25519 AAAA... user@host` |
| `TF_VAR_k3s_token` | K3s cluster join token | Terraform `k3s` -> `generated_vars.yml` | Yes | Empty |
| `SEC0_POSTGRES_PASSWORD` | PostgreSQL `postgres` superuser password | `deploy-sec0.sh` -> `sec0-infra-pg` | Yes | Empty |
| `SEC0_POSTGRES_INFISICAL_PASSWORD` | PostgreSQL `infisical` user password | `deploy-sec0.sh` -> `sec0-infra-pg`, `sec0-infisical-keys` | Yes | Empty |
| `SEC0_REDIS_PASSWORD` | Redis password | `deploy-sec0.sh` -> `sec0-infra-redis`, `sec0-infisical-keys` | Yes | Empty |
| `SEC0_INFISICAL_ENCRYPTION_KEY` | Infisical root encryption key (`openssl rand -hex 16`) | `deploy-sec0.sh` -> `sec0-infisical-keys` | Yes | Empty |
| `SEC0_INFISICAL_AUTH_SECRET` | Infisical JWT auth secret (`openssl rand -base64 32`) | `deploy-sec0.sh` -> `sec0-infisical-keys` | Yes | Empty |
| `SEC0_INFISICAL_CLIENT_ID` | Universal Auth Client ID (Phase B) | `deploy-sec0.sh`, `verify-infisical-sync.sh` | Yes | Empty |
| `SEC0_INFISICAL_CLIENT_SECRET` | Universal Auth Client Secret (Phase B) | `deploy-sec0.sh`, `verify-infisical-sync.sh` | Yes | Empty |
| `INFISICAL_SITE_URL` | External Infisical URL (`SITE_URL`) | `deploy-sec0.sh` -> `sec0-infisical-keys` | No | `https://vault.example.com` |
| `INFISICAL_API_URL` | External Infisical API URL | `verify-infisical-sync.sh` | No | `https://vault.example.com/api` |
| `INFISICAL_PROJECT_ID` | Infisical project UUID for CLI sync check | `verify-infisical-sync.sh` | No | Empty |

## Script options

| Variable | Default | Consumer | Effect |
|---|---|---|---|
| `DRY_RUN` | `0` | `scripts/lib.sh` | `1` runs Helm/kubectl in client dry-run mode |
| `KUBE_CONTEXT` | current context | `scripts/lib.sh` | Passes `--context` / `--kube-context` |
| `HELM_WAIT`, `HELM_INFISICAL` | `0`, `0` | `scripts/lib.sh` | Internal flags used by deploy scripts |
| `REMOVE_STATEMENT_PARSER` | `0` | `scripts/deploy-apps.sh` | `1` uninstalls the legacy `statement-parser` release in `n8n` after both parser rollouts |
| `CONFIRM_DESTROY` | unset | `scripts/destroy-cluster.sh` | Must equal `yes` to destroy stacks |
| `INFISICAL_ENV_SLUG` | `dev` | `scripts/verify-infisical-sync.sh` | Target Infisical environment |
| `PROXMOX_PASS`, `PROXMOX_ROLE`, `PROXMOX_USER` | prompt, `TerraformProv`, `terraform-prov@pve` | `terraform/scripts/add-proxmox-user.sh` | Proxmox IAM bootstrap settings |

## Terraform variables and `local/` overrides

- **`terraform/live/global.tfvars`** (symlinked as `global.auto.tfvars` in both stacks): `proxmox_api_url`, `proxmox_sdn_node`, `proxmox_host_ip`, `ciuser`.
- **`terraform/live/core-infra/terraform.tfvars`**: `proxmox_tls_insecure`.
- **`terraform/live/k3s/terraform.tfvars`**: `proxmox_tls_insecure`, `proxmox`, `clone_template_id` (`9001`), `disk_size_gb` (`32`), `node_groups` (`server`, `agent`).
- **`local/*.yaml`**: Gitignored Helm overrides for real domain names and `infisical.projectId`; see [`local/README.md`](../local/README.md).

## Hardcoded addresses outside `global_vars.yml`

If you renumber the VLANs, also update:

- [`ansible/k3s-ansible/inventory.yml`](../ansible/k3s-ansible/inventory.yml): node IPs (`10.0.3.21`, `10.0.3.31`) and `--tls-san 10.0.3.20`.
- [`ansible/k3s-ansible/roles/prereq/tasks/main.yml`](../ansible/k3s-ansible/roles/prereq/tasks/main.yml): `nameserver 10.0.3.1` in `/etc/rancher/k3s/resolv.conf`.
- [`terraform/live/core-infra/firewall.tf`](../terraform/live/core-infra/firewall.tf): `10.0.0.0/16` source CIDR.
- [`services/infra/traefik/values.yaml`](../services/infra/traefik/values.yaml): LoadBalancer VIP `10.0.3.22`.
- [`services/infra/postgresql/`](../services/infra/postgresql/values.yaml): LoadBalancer VIP `10.0.3.23` (`templates/external-service.yaml`), `10.42.0.0/16` / `10.0.3.0/24` / `10.0.2.0/24` (`values.yaml`, `templates/networkpolicy.yaml`), and `externalHost: 10.0.3.23` in [`provisioning-tenants.yaml`](../services/infra/postgresql-operator/templates/provisioning-tenants.yaml).
- [`services/apps/jellyarr/values.yaml`](../services/apps/jellyarr/values.yaml): `global.nfs.server` (`10.0.2.99`), `mediaPath` (`/media`), `downloadsPath` (`/Tank`), and `nodeSelector` (`k3s-agent-1`).
