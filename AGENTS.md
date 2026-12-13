# Agent instructions

## Project summary

`happyhouse` is infrastructure as code for a home lab: one Proxmox VE host, a Traefik edge proxy LXC, a two-node K3s cluster, and its services.
Terraform creates the SDN network, firewall rules, VM template, and VMs. Ansible installs K3s and kube-vip. Helm charts and shell scripts deploy the platform and applications.
The repository is public and describes only live components.

## Layout

| Path | Content |
|---|---|
| `global_vars.yml` | Single source of truth for addresses, NFS shares, K3s version, and kube-vip version |
| `terraform/` | Stacks `live/core-infra` and `live/k3s`, module `modules/proxmox_vm`, bootstrap scripts |
| `ansible/` | Vendored `k3s-ansible` and maintenance playbooks (`reboot_cluster.yml`, `resize_disks.yml`) |
| `services/` | Helm charts and Secret Zero templates (`infra/`, `infisical/`, `apps/`) |
| `scripts/` | Ordered deploy path (`lib.sh` holds shared functions) and `check-docs.sh` |
| `local/` | Gitignored environment overrides (`*.example.yaml` and `README.md` are tracked) |
| `specs/` | Active Spec Kit workspace (`specs/NNN-name/`); finished decisions live in `docs/adr/` |
| `docs/` | Architecture, networking/storage, secrets, deployment, operations, catalog, config, ADRs |
| `.specify/`, `.agents/skills/` | Spec Kit runtime, project constitution, and agent skills |

## Validation commands

Run the checks that apply to your change before reporting completion:

```bash
pre-commit run --all-files
./scripts/check-docs.sh
terraform fmt -check -recursive terraform
terraform -chdir=terraform/live/core-infra validate
terraform -chdir=terraform/live/k3s validate
(source scripts/lib.sh; for c in services/*/*/; do c="${c%/}"; [ -f "$c/Chart.yaml" ] || continue; ensure_deps "$c"; helm lint "$c" -f services/infra/infisical-happyhouse.yaml --set infisical.projectId=test-project-id; done)
bash -n scripts/*.sh terraform/scripts/*.sh
(cd ansible/k3s-ansible && ansible-playbook -i inventory.yml --syntax-check playbooks/site.yml playbooks/reset.yml ../reboot_cluster.yml ../resize_disks.yml)
```

`DRY_RUN=1` runs a deploy script in client dry-run mode (still queries the cluster API).
Never run a deploy script without `DRY_RUN=1`, `terraform apply`, `terraform destroy`, or an Ansible playbook without explicit owner approval.

## Secret rules

- Never read or print `.env`, `*.tfvars` (only `*.tfvars.example`), `*.tfstate*`, plan files, or `ansible/k3s-ansible/vars/generated_vars.yml`.
- Never read or print any file in `local/` except `README.md` and `*.example.yaml`.
- Never write a real domain, local username, home path, credential, or real Infisical project ID into a tracked file.
- Use `example.com` for hostnames and `00000000-0000-0000-0000-000000000000` in example files. Private RFC1918 addresses (`10.x.x.x`) stay as-is.
- Store new application secrets in Infisical, or in `.env` and `.env.example` (empty value) for Secret Zero.

## Documentation rules

- Derive every fact from tracked files; never write from memory.
- Keep `docs/service-catalog.md` in sync with `Chart.yaml`, `Chart.lock`, and script version constants (`./scripts/check-docs.sh` verifies this).
- Keep `scripts/README.md` in sync with `scripts/*.sh` and `docs/configuration.md` in sync with `.env.example`.
- Write concise, direct prose with relative links and Mermaid diagrams. Avoid boilerplate repetition across files.

## Workflow

- Use Spec Kit as the planning and execution workflow for multi-step infrastructure changes. Do not create a second plan for the same change.
- Multi-step infrastructure features start with a spec in `specs/NNN-name/`. Archive or remove finished spec folders once lasting decisions are recorded in `docs/adr/`.
- `.specify/memory/constitution.md` defines the core architectural constraints.
- Use `.agents/skills/commit/SKILL.md` for commit messages. Never add `Co-Authored-By`, `SDD-###`, or AI attribution trailers.

<!-- SPECKIT START -->
<!-- SPECKIT END -->
