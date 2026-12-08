# Operations and troubleshooting

## Day-2 runbooks

### Ordered cluster reboot

Stops `k3s-agent`, stops `k3s`, reboots `k3s-server-1` first, then reboots `k3s-agent-1`:

```bash
(cd ansible/k3s-ansible && ansible-playbook -i inventory.yml ../reboot_cluster.yml)
kubectl get nodes
```

### Scale node CPU, RAM, or disk

1. Update `cores`, `memory_mb`, `memory_min_mb`, or `disk_size_gb` under `node_groups` in `terraform/live/k3s/terraform.tfvars`.
2. Apply the `k3s` stack (source `.env` first):

   ```bash
   (set -a && source .env && set +a && terraform -chdir=terraform/live/k3s apply)
   ```

3. If you grew `disk_size_gb`, expand `/dev/sda1` and the ext4 filesystem inside the guests:

   ```bash
   (cd ansible/k3s-ansible && ansible-playbook -i inventory.yml ../resize_disks.yml)
   ```

4. Run the ordered reboot playbook above if guest CPU/RAM changes require a clean restart.

### Add and expose a new service

1. Draft a spec and plan in `specs/NNN-name/` if the change is non-trivial.
2. Add a chart under `services/apps/<name>/` (or add a component to an existing chart) with a Traefik `IngressRoute` on entrypoint `web` (`Host(\`<sub.example.com>\`)`).
3. If the service needs secrets, add an `InfisicalSecret` referencing `infisical/infisical-auth-token` and guard against an unset or zero `infisical.projectId` (see `services/apps/actual-budget/templates/infisical-secret.yaml`).
4. Add `local/<release>.values.example.yaml` (and your gitignored `local/<release>.values.yaml`), add a `helm_release` call to `scripts/deploy-apps.sh` (`HELM_INFISICAL=1` if using Infisical), and update `services/README.md` and `docs/service-catalog.md`.
5. Because the edge proxy uses a wildcard `HostRegexp` catch-all router (`*.example.com` -> `10.0.3.22:80`), only a local DNS A/CNAME record pointing at `10.0.2.10` is needed outside the cluster.
6. Run `./scripts/check-docs.sh` and `pre-commit run --all-files`.

### Check PostgreSQL backups and Infisical sync

```bash
kubectl get cronjob,jobs -n infra
./scripts/verify-infisical-sync.sh
```

### Destroy the cluster

Deletes all K3s VMs (`k3s`) and SDN/firewall resources (`core-infra`) tracked in local Terraform state:

```bash
CONFIRM_DESTROY=yes ./scripts/destroy-cluster.sh
```

## Troubleshooting

| Symptom | Cause | Resolution |
|---|---|---|
| Proxmox `HTTP 595`, `bridge 'k3snet' does not exist`, `QEMU exited with code 1`, or `HTTP 403` on guest agent | Proxmox SSH/API behavior, async SDN apply, VNet vs zone naming, or missing `VM.GuestAgent.*` privileges | See the seven root causes and fixes in [ADR 0001](adr/0001-proxmox-sdn-and-vm-provisioning.md) |
| External DNS lookups from pods fail or append `home.arpa` | Host `resolv.conf` search domain inherited by CoreDNS | Ensure `prereq` wrote `/etc/rancher/k3s/resolv.conf` (`ndots:1`) and `inventory.yml` passes `--resolv-conf` |
| SQLite lock errors or empty `/downloads` in `jellyarr` | SQLite over NFSv4 locking or missing `subPath: downloads` / UID `1000:3002` ownership on `/export/appdata` | Keep SQLite on `local-path` claims and `chown -R 1000:3002` on the NAS; see [ADR 0003](adr/0003-media-stack-chart-and-storage.md) |
| `helm upgrade init-meta` fails on `PersistentVolumeClaim "infra-redis-pvc" is invalid: spec: Forbidden` | Live cluster bound `infra-redis-pvc` to static NFS PV `infra-redis-pv`, whereas repo template uses `local-path` | Migrate `infra-redis-pvc` to `local-path` (delete/recreate PVC during maintenance) before upgrading `init-meta` |
| Helm fails with `Set a real infisical.projectId in local/infisical.yaml` | `local/infisical.yaml` is missing or still contains `00000000-0000-0000-0000-000000000000` | Set your real Infisical project UUID in `local/infisical.yaml` |
| `deploy-sec0.sh` fails with `required variable ... is empty or unset` | Missing variable in `<repo-root>/.env` (such as `INFISICAL_SITE_URL`) | Compare `.env` against [`.env.example`](../.env.example) |
| Edge proxy returns `502` or `404` for `<app>.example.com` | Cluster Traefik VIP `10.0.3.22` unreachable (`502`), or `Host` rule mismatch between `local/*.values.yaml` and request (`404`) | Test `curl -H "Host: <app>.<domain>" http://10.0.3.22/` directly from LAN and inspect `IngressRoute` rules |
