# ADR 0002: Secret Zero bootstrap for Infisical

- **Status:** Accepted
- **Date:** 2026-06-04

## Context

Infisical serves as the single secret store for cluster workloads, synced into Kubernetes `Secret` objects by the Infisical Secrets Operator. To stay within the 12 GB Proxmox RAM budget, Infisical shares the tier-0 PostgreSQL and Redis instances in `infra` instead of running bundled databases.

This creates a bootstrap cycle: Infisical cannot start before PostgreSQL and Redis have credentials and Infisical has encryption/auth keys, and the operator cannot authenticate to Infisical before a project and Universal Auth machine identity exist.

## Decision

Keep a small, fixed set of bootstrap secrets (**Secret Zero**) in gitignored `<repo-root>/.env` (schema in [`.env.example`](../../.env.example)), render `sec0-*.yaml` templates in memory with explicit `envsubst` variable allowlists via [`scripts/deploy-sec0.sh`](../../scripts/deploy-sec0.sh), and pipe directly to `kubectl apply`:

1. **Phase A (before tier-0 Helm releases):** Creates `infra/sec0-infra-pg` (PostgreSQL superuser, `infisical` DB password, and Crossplane `ProviderConfig` connection keys), `infra/sec0-infra-redis`, and `infisical/sec0-infisical-keys` (DB URI, Redis URL, encryption/auth keys, `SITE_URL`).
2. **Phase B (after one-time Infisical UI setup):** Once `SEC0_INFISICAL_CLIENT_ID` and `SEC0_INFISICAL_CLIENT_SECRET` are populated in `.env`, re-running `deploy-sec0.sh` creates `infisical/infisical-auth-token` for `InfisicalSecret` custom resources.

[`scripts/generate-sec0-keys.sh`](../../scripts/generate-sec0-keys.sh) generates random Phase A keys using `openssl`. All application secrets live in Infisical, while real domain names and `infisical.projectId` live in gitignored `local/*.yaml`.

## Consequences

- Breaks the tier-0 circular dependency with zero plaintext secrets or rendered `Secret` manifests on disk or in git.
- `deploy-sec0.sh` is idempotent and supports `DRY_RUN=1`.
- Requires the operator to back up `<repo-root>/.env` offline and complete one manual Infisical UI step between Phase A and Phase B.
