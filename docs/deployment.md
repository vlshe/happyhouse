# Deployment

End-to-end bootstrap guide from a prepared Proxmox VE host to running applications.

## Prerequisites

- **Proxmox VE host** (`10.0.2.3`) with SSH root key loaded in `ssh-agent`, bridge `vmbr0` carrying VLAN 4 and VLAN 30, and free VM IDs `200`, `201`, and `9001`.
- **NAS** (`10.0.2.99`) exporting `/appdata`, `/media` (`library/movies`, `library/shows`), and `/Tank` (`downloads`) to `10.0.3.0/24`, owned by `1000:3002` on media/appdata directories.
- **Edge proxy** (`10.0.2.10`) running Traefik with the catch-all router forwarding `*.example.com` to `http://10.0.3.22:80` (see [Networking and storage](networking-and-storage.md#edge-proxy-catch-all-configuration-on-100210)).
- **Workstation tools:** `terraform`, `ansible-playbook`, `kubectl`, `helm`, `envsubst`, `openssl`, `curl`, `python3`, `git`, `ssh`, and optionally `infisical` (versions in the [service catalog](service-catalog.md#workstation-tools)).

## Values to customize for another environment

1. **Proxmox API token:** Run [`terraform/scripts/add-proxmox-user.sh`](../terraform/scripts/add-proxmox-user.sh) as `root` on Proxmox to create role `TerraformProv` and print the two `TF_VAR_proxmox_api_token_*` lines.
2. **`.env`:** Copy [`.env.example`](../.env.example) to `.env`, paste the Proxmox token, VM password, SSH public key, a random `TF_VAR_k3s_token`, `INFISICAL_SITE_URL`, `INFISICAL_API_URL`, and output from `./scripts/generate-sec0-keys.sh`.
3. **Terraform variable files:** Copy `terraform/live/global.tfvars.example` to `terraform/live/global.tfvars`, symlink it as `global.auto.tfvars` in `core-infra/` and `k3s/`, and copy each stack's `terraform.tfvars.example` to `terraform.tfvars`.
4. **Network and storage:** Update [`global_vars.yml`](../global_vars.yml) and matching IPs in [`ansible/k3s-ansible/inventory.yml`](../ansible/k3s-ansible/inventory.yml), [`services/infra/traefik/values.yaml`](../services/infra/traefik/values.yaml), [`services/infra/postgresql/`](../services/infra/postgresql/values.yaml), and [`services/apps/jellyarr/values.yaml`](../services/apps/jellyarr/values.yaml) (full list in [Configuration](configuration.md#hardcoded-addresses-outside-global_varsyml)).
5. **Domain overrides:** Copy `local/*.example.yaml` to `local/*.yaml` and replace `example.com` with your domain (see [`local/README.md`](../local/README.md)).

## Ordered bootstrap sequence

```mermaid
flowchart TD
    S1["1. ./scripts/bootstrap-cluster.sh<br>(Terraform core-infra + k3s, Ansible site.yml)"]
    S2["2. ./scripts/deploy-platform.sh<br>(init-meta, traefik, monitoring)"]
    S3["3. ./scripts/deploy-core-data.sh<br>(Secret Zero Phase A, redis, postgresql, infisical,<br>operator, crossplane, provider-sql, postgresql-operator)"]
    S4["4. Manual Infisical UI setup + ./scripts/deploy-sec0.sh<br>(Project ID -> local/infisical.yaml; Universal Auth -> .env Phase B)"]
    S5["5. ./scripts/deploy-apps.sh<br>(jellyarr, actual-budget, n8n)"]

    S1 --> S2 --> S3 --> S4 --> S5
```

### Step 1: Provision VMs and K3s

```bash
./scripts/bootstrap-cluster.sh
kubectl --context k3s-ansible get nodes -o wide
```

Applies `terraform/live/core-infra` (SDN, firewall, Debian cloud-init template `9001`), applies `terraform/live/k3s` (VMs `200`–`201` + `generated_vars.yml`), and runs `ansible/k3s-ansible/playbooks/site.yml` (merges context `k3s-ansible` into `~/.kube/config`). Export `KUBE_CONTEXT=k3s-ansible` in `.env` if it is not your default context.

### Step 2: Deploy platform services

```bash
./scripts/deploy-platform.sh
helm list -A
```

Installs `init-meta` (`nfs-csi` + `nfs-storage`), `traefik` (`10.0.3.22`), and `monitoring`. `infra/infra-redis-pvc` binds to the static NFS volume `infra-redis-pv` (migration to `local-path` is tracked in [Roadmap](roadmap.md)).

### Step 3: Deploy Secret Zero (Phase A) and core data

```bash
./scripts/deploy-core-data.sh
kubectl get pods -n infra -n infisical
```

Applies Phase A Secrets, then installs and waits for `redis`, `postgresql` (`10.0.3.23`), `infisical`, `infisical-operator`, `crossplane`, `provider-sql`, and `postgresql-operator`.

### Step 4: Configure Infisical and apply Secret Zero (Phase B)

1. Open `https://vault.<your-domain>` (routed via the edge proxy), create the admin account, organization, and project (`dev` environment).
2. Put the project UUID into `local/infisical.yaml` (`infisical.projectId`) and `.env` (`INFISICAL_PROJECT_ID`).
3. In Infisical, create folder `/actual-budget` with secrets `ACTUAL_BUDGET_API_KEY` (HTTP API token) and `ACTUAL_SERVER_PASSWORD` (Actual server password).
4. In Infisical, create folder `/n8n` with secrets `N8N_DB_PASSWORD`, `N8N_ENCRYPTION_KEY`, `N8N_RUNNERS_AUTH_TOKEN`, and `N8N_SANDBOX_API_KEY`.
5. Create a Machine Identity with **Universal Auth**, grant it access to the project, and copy its Client ID and Client Secret into `.env` (`SEC0_INFISICAL_CLIENT_ID`, `SEC0_INFISICAL_CLIENT_SECRET`).
6. Apply Phase B credentials and optionally verify sync:

   ```bash
   ./scripts/deploy-sec0.sh
   ./scripts/verify-infisical-sync.sh
   ```

### Step 5: Deploy applications

```bash
./scripts/deploy-apps.sh
kubectl get pods -n media -n default -n n8n
kubectl get infisicalsecret,ingressroute -A
```

Pre-creates `Namespace/media` with Helm adoption metadata on first install, then deploys `jellyarr`, `actual-budget`, `postgresql-operator` tenants, and `n8n`. The operator also configures the Firefly tenant. Set `FIREFLY_ENABLED=1` to deploy the Firefly application after configuring its secrets. See [Firefly III deployment](operations.md#firefly-iii-deployment-and-backups). Pass `DRY_RUN=1` to any `deploy-*.sh` script to test client rendering without mutating the cluster.
