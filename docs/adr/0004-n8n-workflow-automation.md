# ADR 0004: n8n workflow automation deployment

- **Status:** Accepted
- **Date:** 2026-12-09

## Context

The K3s cluster needs a workflow automation service within the 16 GB Proxmox host RAM limit (`k3s-server-1` has 3.8 GiB RAM, and `k3s-agent-1` has 6.8 GiB RAM). The deployment must align with shared PostgreSQL backups, Infisical secret sync, NAS NVMe storage tiers, and the two-tier Traefik ingress chain.

## Decision

### 1. Single-pod regular mode with shared PostgreSQL

Deploy [`services/apps/n8n`](../../services/apps/n8n) as one `n8n` pod (`strategy.type: Recreate`) in namespace `n8n` pinned to `k3s-agent-1`. Register tenant `n8n` in [`services/infra/postgresql-operator/values.yaml`](../../services/infra/postgresql-operator/values.yaml) so Crossplane provisions `Role/n8n`, `Database/n8n`, `Grant/n8n-n8n-grant`, and `Secret/n8n-db-secret`.

Queue mode (`EXECUTIONS_MODE=queue`) is not used because worker pods and Redis queues add RAM overhead that the home lab does not need.

### 2. Version-matched external task runners sidecar

Run `ghcr.io/n8n-io/runners` as a sidecar container in the same pod with `N8N_RUNNERS_MODE=external` and a shared `image.tag` (`3.5.5`). The sidecar connects to the task broker on `127.0.0.1:5679` using `N8N_RUNNERS_AUTH_TOKEN` from Infisical and stops idle runner processes after 15 seconds. `N8N_RUNNERS_MAX_OLD_SPACE_SIZE=384` caps the JavaScript heap inside the `768Mi` container limit.

### 3. Hybrid PostgreSQL and NAS NVMe storage

Store workflows, credentials, and execution metadata in `infra/postgresql` (`local-path` SSD), which `postgresql-nightly-backup` dumps nightly to `/appdata`. Mount a `5Gi` `nfs-appdata-csi` claim (`n8n-data`, UID `1000`, GID `3002`) at `/home/node/.n8n` for binary workflow files and installed community packages.

### 4. Forwarded headers in two-tier Traefik ingress

Add `ports.web.forwardedHeaders.trustedIPs` (`10.0.2.10/32`, `10.0.3.0/24`, `10.42.0.0/16`) to [`services/infra/traefik/values.yaml`](../../services/infra/traefik/values.yaml). This preserves `X-Forwarded-Proto: https` and `X-Forwarded-For` from the edge proxy LXC (`10.0.2.10`) so `n8n` accepts `N8N_SECURE_COOKIE=true` and `N8N_PROXY_HOPS=2`. Expose `n8n.example.com` on the private LAN and VPN only.

### 5. Internal SearXNG web search backend

Deploy `ghcr.io/searxng/searxng` as an internal-only `ClusterIP` service (`n8n-searxng:8080`) inside namespace `n8n` with JSON output enabled and `N8N_INSTANCE_AI_SEARXNG_URL` set on `n8n`. An init container writes a fresh per-pod `secret_key` into an `emptyDir` volume so no static secret is stored in git.

### 6. Internal n8n Sandbox service (`1.18.1`)

Deploy `n8nio/n8n-sandbox-service-api:1.18.1` and `n8nio/n8n-sandbox-service-runner-dind:1.18.1` (`n8nio/n8n-sandbox-service-sandbox:1.18.1`) in one pod (`n8n-sandbox`) behind internal `ClusterIP` service `n8n-sandbox:8080` on `k3s-agent-1`. An init container runs `bootstrap-mtls.sh` into an `emptyDir` volume for localhost mTLS between the API and runner. Because `k3s-agent-1` runs Debian 12 without Sysbox, the runner uses `privileged: true` with `capacityTotal: 4`, `defaultMemoryMb: 512`, and a `2Gi` memory limit; it is never exposed outside the cluster.

## Consequences

- Nightly `pg_dump` backups automatically include the `n8n` database without extra CronJobs.
- JavaScript and Python Code nodes run isolated from the main `n8n` process without 2.x/3.x internal runner deprecation warnings.
- `scripts/deploy-core-data.sh` disables `postgresql-operator` tenant provisioning during clean Phase A bootstrap before Infisical has a project UUID, and `scripts/deploy-apps.sh` reconciles tenants in Step 5.
