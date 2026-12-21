# Scripts

Ordered deployment, teardown, Secret Zero, and verification scripts.

## Script table

| Script | Purpose | Required variables | Order | Changes the cluster |
|---|---|---|---|---|
| [bootstrap-cluster.sh](bootstrap-cluster.sh) | Applies Terraform stacks `core-infra` and `k3s`, then runs Ansible `playbooks/site.yml` | `TF_VAR_proxmox_api_token_id`, `TF_VAR_proxmox_api_token_secret`, `TF_VAR_vm_password`, `TF_VAR_ssh_public_key`, `TF_VAR_k3s_token` | 1 | Yes (Proxmox + VMs) |
| [deploy-platform.sh](deploy-platform.sh) | Installs `init-meta` (NFS CSI + storage), `traefik`, and `monitoring` | None | 2 | Yes |
| [deploy-core-data.sh](deploy-core-data.sh) | Runs `deploy-sec0.sh`, then installs `redis`, `postgresql`, `infisical`, `infisical-operator`, `crossplane`, `provider-sql`, and `postgresql-operator` | Variables of `deploy-sec0.sh` | 3 | Yes |
| [deploy-sec0.sh](deploy-sec0.sh) | Applies Secret Zero Kubernetes Secrets (`infra` and `infisical` namespaces) via `envsubst` | Phase A: `SEC0_POSTGRES_PASSWORD`, `SEC0_POSTGRES_INFISICAL_PASSWORD`, `SEC0_REDIS_PASSWORD`, `SEC0_INFISICAL_AUTH_SECRET`, `SEC0_INFISICAL_ENCRYPTION_KEY`, `INFISICAL_SITE_URL`. Phase B: `SEC0_INFISICAL_CLIENT_ID`, `SEC0_INFISICAL_CLIENT_SECRET` | 3, 4 | Yes |
| [deploy-apps.sh](deploy-apps.sh) | Installs `jellyarr` (`media`) and `actual-budget` (`default`). Reconciles `postgresql-operator`, then installs `n8n`, `monobank-parser`, and `kredobank-parser` (`n8n`). With `FIREFLY_ENABLED=1`, waits for the Firefly database and installs `firefly-iii` (`default`). Waits for both parser rollouts. With `REMOVE_STATEMENT_PARSER=1`, uninstalls the legacy `statement-parser` release. | Real `infisical.projectId` in `local/infisical.yaml` | 5 | Yes |
| [migrate-finance-db.sh](migrate-finance-db.sh) | Writes `db/finance/migrations/*.sql` to ConfigMap `finance-db-migrations` and runs the one-shot `dbmate` Job `finance-db-migrate` in `n8n` | Secret `finance-db-secret` in `n8n` (`--dry-run` needs no cluster) | After 5 | Yes |
| [run-firefly-backfill.sh](run-firefly-backfill.sh) | Writes `scripts/firefly-backfill.py` to ConfigMap `firefly-backfill-script` and runs the one-shot Job `firefly-backfill` in `n8n` | Secrets `finance-db-secret` and `firefly-backfill-secret` in `n8n` (`--dry-run` needs no cluster) | After 5 | Yes |
| [n8n-workflows.sh](n8n-workflows.sh) | Subcommands `check`, `import`, and `export` for n8n workflow JSON files; `import` fills `__KEY__` placeholders from `local/n8n-finance.yaml` | `local/n8n-finance.yaml` for `import` and `export` | After 5 | `import` only |
| [destroy-cluster.sh](destroy-cluster.sh) | Destroys Terraform stacks `k3s` and `core-infra` from local state and removes generated files | `CONFIRM_DESTROY=yes` and the five `TF_VAR_*` variables | - | Yes (destroys cluster) |
| [generate-sec0-keys.sh](generate-sec0-keys.sh) | Prints random `export SEC0_*` lines using `openssl` (writes no file) | None | - | No |
| [verify-infisical-sync.sh](verify-infisical-sync.sh) | Authenticates the machine identity and writes/reads test secret `TEST_SC002` via `infisical` CLI | `INFISICAL_API_URL`, `INFISICAL_PROJECT_ID`, `SEC0_INFISICAL_CLIENT_ID`, `SEC0_INFISICAL_CLIENT_SECRET` | - | No (writes test key in Infisical) |
| [check-docs.sh](check-docs.sh) | Verifies catalog versions, script rows, `.env.example` coverage, paths, and privacy rules | None | - | No |
| [check-sensitive-data.sh](check-sensitive-data.sh) | Blocks forbidden local/secret files and scans diffs or tracked files for real UUIDs, home paths, emails, and `local/sensitive-patterns.txt` rules | None | - | No |
| [ai-privacy-review.sh](ai-privacy-review.sh) | Runs an AI diff review (`claude` or `kilo` CLI) on `pre-push` to block real configs, domains, PII, and secrets | None (`AI_REVIEW_CLI`, `SKIP_AI_PRIVACY_REVIEW` optional) | - | No |
| [lib.sh](lib.sh) | Shared library sourced by deploy scripts (`.env` loader, `kube`, `helm_release`, `local/` overrides) | None | - | No |

See [Deployment](../docs/deployment.md) for the full step-by-step bootstrap sequence including manual Infisical setup between steps 3 and 5.

## Options

- **`DRY_RUN=1`:** Runs `deploy-platform.sh`, `deploy-core-data.sh`, `deploy-sec0.sh`, and `deploy-apps.sh` using `helm upgrade --install --dry-run=client --hide-secret` and `kubectl apply --dry-run=client`. Requires read access to the cluster API.
- **`KUBE_CONTEXT=<name>`:** Sets `--context` / `--kube-context` on `kubectl` and Helm calls (can be exported in `.env` or on the command line).
- **`HELM_WAIT=1`:** Enabled inside `deploy-core-data.sh` so each tier-0 data/secret release becomes ready before dependents start. Disabled in `deploy-platform.sh` (`local-path` claims use `WaitForFirstConsumer`) and `deploy-apps.sh`.
