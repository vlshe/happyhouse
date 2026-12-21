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

### Firefly III deployment and backups

The chart is available but is not yet deployed. It uses the `firefly_iii` PostgreSQL database. The application runs in namespace `default`.

1. Create `FIREFLY_III_DB_PASSWORD` and `APP_KEY` in the Infisical path `/firefly-iii`. Use exactly 32 characters for `APP_KEY`.
2. Set the Infisical project ID in the shared local override. Set the Firefly domain override as needed.
3. Keep `ingress.enabled` set to `false`. This is the chart default.
4. Install Firefly III manually with Helm (none of the `scripts/deploy-*.sh` scripts deploy Firefly III):

   ```bash
   helm upgrade --install postgresql-operator services/infra/postgresql-operator -n infra \
     -f services/infra/infisical-happyhouse.yaml -f local/infisical.yaml \
     --set tenants.firefly-iii.enabled=true
   kubectl wait --for=condition=Ready role.postgresql.sql.crossplane.io/firefly-iii --timeout=5m
   kubectl wait --for=condition=Ready database.postgresql.sql.crossplane.io/firefly-iii --timeout=5m
   helm upgrade --install firefly-iii services/apps/firefly-iii -n default \
     -f services/infra/infisical-happyhouse.yaml -f local/infisical.yaml -f local/firefly-iii.values.yaml
   ```

5. Check the Firefly III deployment and CronJob in namespace `default`. The chart schedules the CronJob at 03:00.
6. Use a port-forward to the Firefly III service on port `8080`. Register the first owner before you enable ingress.
7. Test registration and sign-in in the owner's browser. The chart sets `COOKIE_SECURE` to `true` and sets `APP_URL` to the configured HTTPS host. Browser behavior through the port-forward is not verified. If registration or sign-in fails, keep ingress disabled and resolve access before proceeding.
8. Set `ingress.enabled` to `true` in the Firefly release override after the first owner registers. Re-run the manual `helm upgrade --install firefly-iii` command with owner approval. Test sign-in in the owner's browser through the configured HTTPS host.

The chart defaults to `firefly.example.com`. When enabled, the ingress restricts source ranges. A network policy permits traffic from the Traefik namespace and the n8n main pod. Policy enforcement and port-forward access have not been verified in the cluster. Register the owner before enabling workflows that can reach Firefly III.

The Firefly tenant entry in `postgresql-operator` is disabled by default (`enabled: false`), and no `scripts/deploy-*.sh` script installs Firefly III. The init container checks migration commands. Some upstream upgrade commands do not propagate failures, so a ready pod does not prove that every upgrade succeeded. Back up and verify the database before an upgrade.

The uploads claim uses `nfs-appdata-csi` with a default size of 2Gi. Test an attachment upload before use. NFS write access has not been verified. The Helm keep annotation retains the claim on release removal; it is not a backup.

The PostgreSQL backup job dumps each non-template database except `postgres`. After provisioning, this includes `firefly_iii`. The database backup does not include the `firefly-iii-uploads` claim. Arrange a separate backup of the uploads claim. Preserve the Infisical `APP_KEY` for recovery. The database uses `deletionPolicy: Orphan`. Removing its tenant retains the database and can prevent removal of its owner role.

### Personal finance workflows

After the finance migration, Firefly III corrections appear in `v_firefly_manual_review`. Review and correct them in Firefly III. Delivery state stays in `transaction_actual_sync` with status `reserved`, `dispatched`, `synced`, or `review`. A dispatched request with an unknown outcome stays dispatched; do not retry it automatically. The owner resolves a review row with `delivery_review_resolve`. The `retry` action removes a review row that has no remote transaction. The `synced` action records the remote group and journal IDs.

The Firefly workflow uses `firefly-iii` as its destination instance ID. Map each source account to its Firefly asset account with that instance ID. The workflow uses the internal Firefly service and its own n8n header-auth credential.

The workflow runs every 15 minutes. It creates new Firefly transactions. It searches every Firefly result page before it creates a transaction. It does not update existing transactions. An uncertain request remains quarantined for operator review.

Six n8n workflows load bank data into the `finance` database and sync it to Actual Budget or Firefly III. See [ADR 0005](adr/0005-personal-finance-ingestion.md).

| Workflow | Trigger | Task |
|---|---|---|
| `WF-0` | Manual | Reads Monobank client info and creates the Monobank accounts |
| `WF-1` | Daily at 06:00 | Fetches Monobank statements, adopts `mono:%` rows, and upserts transactions |
| `WF-2` | Every 15 minutes | Parses Kredobank statement files from Google Drive and loads them |
| `WF-3` | Every 15 minutes | Sends pending transactions to Actual Budget |
| `WF-4` | Every 15 minutes | Parses Monobank statement files (`pdf`, `xls`, `xlsx`, `csv`) from Google Drive and loads them |
| `WF-5` | Every 15 minutes | Creates new Firefly III transactions and flags later corrections for manual review |

#### Set up

1. Deploy the apps. `./scripts/deploy-apps.sh` installs `n8n`, `monobank-parser`, and `kredobank-parser`. The `monobank-parser` chart pulls the `ghcr.io/example/monobank-parser-api` image. The `kredobank-parser` chart pulls the `ghcr.io/example/kredobank-parser-api` image. Each parser repository builds and publishes its own image. Set the real image repository and digest in `local/monobank-parser.values.yaml` and `local/kredobank-parser.values.yaml`.
2. Apply the database schema:

   ```bash
   ./scripts/migrate-finance-db.sh
   ```

   Use `--dry-run` to print the manifests. A second run changes nothing.
3. Create the five n8n credentials. See [Secrets](secrets.md#n8n-finance-credentials).
4. Create the Google Drive folders for the inbox, `processed`, `unsupported`, and `failed` files.
5. Copy the example file and set the credential IDs and folder IDs:

   ```bash
   cp local/n8n-finance.example.yaml local/n8n-finance.yaml
   ```

6. Check the workflow files, then import them:

   ```bash
   ./scripts/n8n-workflows.sh check
   ./scripts/n8n-workflows.sh import
   ```

    Imported workflows are inactive. Activate `WF-1`, `WF-2`, `WF-3`, `WF-4`, and `WF-5` in the n8n UI after the tests below.
7. Apply the [reference bank seed](../db/finance/seeds/001_reference.sql) with a trusted database client. The migration script does not apply seeds. Run `WF-0` manually. It creates one account for each Monobank account.
8. Create each Kredobank account in `account`. Set `bank_id` to the `bank.id` where `bank.code = 'kredobank'`. Set `iban`, `name`, and `currency`. See the [account schema](../db/finance/migrations/202612130001_initial_schema.sql). `WF-2` matches the bank, IBAN, and currency.
9. Add one or more `account_actual_target` rows for each account. Set `account_id`, `actual_budget_id`, and `actual_account_id`. `WF-3` skips accounts without target rows.
10. Add one or more Firefly target rows for each account. Set `account_id`, `provider` to `firefly`, `instance_id` to `firefly-iii`, and `remote_account_id` to the Firefly asset account ID. `WF-5` skips accounts without target rows.
11. Replace the legacy `statement-parser` release. Run `./scripts/deploy-apps.sh` to deploy `monobank-parser` and `kredobank-parser` and wait for their rollouts. Switch the active `WF-2` and `WF-4` workflows to the new parser routes. Verify both routes. Then uninstall the legacy release:

    ```bash
    REMOVE_STATEMENT_PARSER=1 ./scripts/deploy-apps.sh
    ```

#### Reprocess Google Drive files

1. Open the `failed` or `unsupported` folder in Google Drive.
2. Fix the cause. Examples: a wrong file format or an account that does not exist in `account`.
3. Move the file to the inbox folder.
4. Wait for the next `WF-2` or `WF-4` run, or run the workflow manually.

A file that `WF-2` or `WF-4` already loaded adds no rows. The SHA-256 of the file content is unique for each account.

#### Cluster Firefly backfill

Use a one-shot Job in namespace `n8n` to run `scripts/firefly-backfill.py` inside the cluster. The Job reads `finance-db-secret` and `firefly-backfill-secret`.

1. Create the Firefly token secret on the cluster:

   ```bash
   kubectl -n n8n create secret generic firefly-backfill-secret \
     --from-literal=token="$FIREFLY_TOKEN"
   ```

2. Ensure the Firefly NetworkPolicy includes the backfill pod rule. Apply it with owner approval:

   ```bash
   helm upgrade --install firefly-iii services/apps/firefly-iii -n default \
     -f services/infra/infisical-happyhouse.yaml -f local/infisical.yaml -f local/firefly-iii.values.yaml
   ```

3. Print the Job manifests:

   ```bash
   ./scripts/run-firefly-backfill.sh --workers 4 --skip-search --dry-run
   ```

4. Run the Job with owner approval:

   ```bash
   ./scripts/run-firefly-backfill.sh --workers 4 --skip-search --wait
   ```

   Omit `--wait` to return immediately. Check logs with:

   ```bash
   kubectl -n n8n logs -f job/firefly-backfill
   ```

#### Known limitations

- `WF-1` reads at most 31 days back. A Monobank hold that Monobank cancels after more than 31 days stays `pending` in Postgres. Review these rows by hand.
- n8n `3.5.5` limits the native retry wait to 5 seconds. The `waitBetweenTries` value of `61000` in `WF-1` does not apply. After Monobank returns HTTP `429`, wait 60 seconds and run `WF-1` again.
- `WF-5` does not update existing Firefly III transactions. It flags bank corrections in `v_firefly_manual_review`. A dispatched request with an unknown outcome stays in `transaction_actual_sync` with status `dispatched`.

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
| `helm upgrade init-meta` fails on `PersistentVolumeClaim "infra-redis-pvc" is invalid: spec: Forbidden` | Live PVC `storageClassName` or `volumeName` differs from the chart template | Keep `nfs-infra-redis-volume.yaml` aligned with `infra-redis-pv`, or scale Redis to 0 and recreate `infra-redis-pvc` during a maintenance window when migrating to `local-path` |
| Helm fails with `Set a real infisical.projectId in local/infisical.yaml` | `local/infisical.yaml` is missing or still contains `00000000-0000-0000-0000-000000000000` | Set your real Infisical project UUID in `local/infisical.yaml` |
| `deploy-sec0.sh` fails with `required variable ... is empty or unset` | Missing variable in `<repo-root>/.env` (such as `INFISICAL_SITE_URL`) | Compare `.env` against [`.env.example`](../.env.example) |
| Edge proxy returns `502` or `404` for `<app>.example.com` | Cluster Traefik VIP `10.0.3.22` unreachable (`502`), or `Host` rule mismatch between `local/*.values.yaml` and request (`404`) | Test `curl -H "Host: <app>.<domain>" http://10.0.3.22/` directly from LAN and inspect `IngressRoute` rules |
