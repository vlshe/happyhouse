# Terraform

Terraform provisions the Proxmox SDN network, cluster firewall rules, Debian cloud-init VM template, and K3s node VMs using the `bpg/proxmox` provider.

## Layout

| Path | Purpose |
|---|---|
| `live/core-infra/` | Stack 1: SDN VLAN zone `k3s`, VNet `k3snet`, subnet, SDN apply task, cluster firewall rules, VM template `9001` |
| `live/k3s/` | Stack 2: K3s server and agent VMs via `modules/proxmox_vm`, plus `ansible/k3s-ansible/vars/generated_vars.yml` |
| `modules/proxmox_vm/` | Reusable cloud-init VM module driven by a `node_groups` map (`vm_id` starts at `200`) |
| `live/global.tfvars.example` | Example shared variables symlinked as `global.auto.tfvars` into each stack |
| `scripts/add-proxmox-user.sh` | Run once as `root` on Proxmox to create role `TerraformProv`, user, and API token |
| `scripts/create-k3s-template.sh` | Uploaded and run via SSH by `core-infra` to build Debian 12 cloud-init template `9001` |

See [ADR 0001](../docs/adr/0001-proxmox-sdn-and-vm-provisioning.md) for the Proxmox SDN and guest-agent design constraints.

## Inputs and state

Both stacks decode [`global_vars.yml`](../global_vars.yml) directly via `yamldecode(file(...))` for VLAN, VNet, subnet, gateway, DNS, and K3s/kube-vip versions. Remaining inputs come from three gitignored sources:

1. **`live/global.tfvars`** (linked as `global.auto.tfvars` in both stacks): `proxmox_api_url`, `proxmox_sdn_node`, `proxmox_host_ip`, `ciuser`.
2. **`live/<stack>/terraform.tfvars`**: `proxmox_tls_insecure`, plus `proxmox`, `clone_template_id`, `disk_size_gb`, and `node_groups` in `k3s`.
3. **`<repo-root>/.env`**: `TF_VAR_proxmox_api_token_id`, `TF_VAR_proxmox_api_token_secret`, `TF_VAR_vm_password`, `TF_VAR_ssh_public_key`, `TF_VAR_k3s_token`.

See [Configuration](../docs/configuration.md) for the full variable tables. Each stack stores a local `terraform.tfstate` file (gitignored).

## Apply, destroy, and validate

Apply `core-infra` before `k3s` ([`scripts/bootstrap-cluster.sh`](../scripts/bootstrap-cluster.sh) runs both in order). Destroy `k3s` before `core-infra` ([`scripts/destroy-cluster.sh`](../scripts/destroy-cluster.sh)).

Validate formatting and configuration from `<repo-root>` without contacting Proxmox:

```bash
terraform fmt -check -recursive terraform
terraform -chdir=terraform/live/core-infra init -backend=false
terraform -chdir=terraform/live/core-infra validate
terraform -chdir=terraform/live/k3s init -backend=false
terraform -chdir=terraform/live/k3s validate
```
