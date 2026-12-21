# Services

Helm charts, upstream values files, and Secret Zero templates for all cluster workloads.

## Layout and release map

| Path | Type | Release | Namespace | Deploy script |
|---|---|---|---|---|
| `infra/init-meta` | Umbrella chart (`nfs-csi` + `nfs-storage`) | `init-meta` | `default` | `deploy-platform.sh` |
| `infra/nfs-csi` | Subchart (`HelmChart` CR -> `csi-driver-nfs`) | via `init-meta` | `kube-system` | `deploy-platform.sh` |
| `infra/nfs-storage` | Subchart (`nfs-appdata-csi` class + PV/PVCs) | via `init-meta` | `default`, `infra` | `deploy-platform.sh` |
| `infra/traefik` | Values file for `traefik/traefik` | `traefik` | `traefik` | `deploy-platform.sh` |
| `infra/monitoring` | Wrapper (`kube-prometheus-stack`) | `monitoring` | `monitoring` | `deploy-platform.sh` |
| `infra/redis` | Wrapper (Bitnami `redis`) | `redis` | `infra` | `deploy-core-data.sh` |
| `infra/postgresql` | Wrapper (Bitnami `postgresql` + backup/LB/NP) | `postgresql` | `infra` | `deploy-core-data.sh` |
| `infisical/vault` | Wrapper (`infisical`) | `infisical` | `infisical` | `deploy-core-data.sh` |
| `infisical/operator` | Wrapper (`secrets-operator`) | `infisical-operator` | `infisical` | `deploy-core-data.sh` |
| `infra/postgresql-operator` | Own templates + `files/provider-sql.yaml` | `postgresql-operator` | `infra` | `deploy-core-data.sh` |
| `apps/jellyarr` | Own templates (6 media apps + PV/PVCs) | `jellyarr` | `media` | `deploy-apps.sh` |
| `apps/actual-budget` | Own templates (server, API, `InfisicalSecret`) | `actual-budget` | `default` | `deploy-apps.sh` |
| `apps/firefly-iii` | Own templates (application, CronJob, `InfisicalSecret`) | `firefly-iii` | `default` | Manual `helm upgrade --install` (excluded from `deploy-*.sh`) |
| `apps/n8n` | Own templates (`n8n`, `task-runner`, `InfisicalSecret`) | `n8n` | `n8n` | `deploy-apps.sh` |
| `apps/monobank-parser` | Own templates (`ClusterIP` parser API, `NetworkPolicy`) | `monobank-parser` | `n8n` | `deploy-apps.sh` |
| `apps/kredobank-parser` | Own templates (`ClusterIP` parser API, `NetworkPolicy`) | `kredobank-parser` | `n8n` | `deploy-apps.sh` |

Additional files:

- `infra/infisical-happyhouse.yaml`: shared `infisical.projectId` placeholder and `envSlug: dev`.
- `infra/sec0-template.yaml`, `infisical/sec0-template.yaml`, `infisical/sec0-operator-auth-template.yaml`: `envsubst` Secret Zero templates applied by [`scripts/deploy-sec0.sh`](../scripts/deploy-sec0.sh).

See the [service catalog](../docs/service-catalog.md) for versions, hosts, and storage claims, and [`local/README.md`](../local/README.md) for domain and project ID overrides.

## Lint and render locally

Chart `.tgz` packages in `charts/` are gitignored. Use `ensure_deps` from [`scripts/lib.sh`](../scripts/lib.sh) to register repositories and build dependencies before linting or rendering:

```bash
(
  source scripts/lib.sh
  for c in services/*/*/; do
    c="${c%/}"
    [ -f "$c/Chart.yaml" ] || continue
    ensure_deps "$c"
    helm lint "$c" -f services/infra/infisical-happyhouse.yaml --set infisical.projectId=test-project-id
  done
)
```
