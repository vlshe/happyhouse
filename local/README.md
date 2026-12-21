# Local overrides

Tracked chart values use `example.com` and a placeholder zero UUID (`00000000-0000-0000-0000-000000000000`).
This folder holds gitignored overrides with your real domain and Infisical project ID.

## Files

| File | Release | Keys |
|---|---|---|
| `infisical.yaml` | `actual-budget`, `firefly-iii`, `n8n`, `postgresql-operator` | `infisical.projectId`, `infisical.envSlug` |
| `traefik.values.yaml` | `traefik` | `ingressRoute.dashboard.matchRule` |
| `monitoring.values.yaml` | `monitoring` | `kube-prometheus-stack.grafana.ingress.hosts` |
| `infisical.values.yaml` | `infisical` | `infisical.ingress.hostName` |
| `jellyarr.values.yaml` | `jellyarr` | `<app>.hosts` for all six media apps |
| `actual-budget.values.yaml` | `actual-budget` | `global.domain` (and optional `infisical.secretsPath`) |
| `firefly-iii.values.yaml` | `firefly-iii` | `global.domain`, `ingress.enabled` |
| `n8n.values.yaml` | `n8n` | `global.domain`, optional `timezone`, optional `infisical.secretsPath` |
| `monobank-parser.values.yaml` | `monobank-parser` | `image.repository`, `image.digest` |
| `kredobank-parser.values.yaml` | `kredobank-parser` | `image.repository`, `image.digest` |
| `n8n-finance.yaml` | None (read by `scripts/n8n-workflows.sh`) | Credential IDs and Google Drive folder IDs for the finance workflow placeholders |

## Setup

1. Copy every example file from the repository root:

   ```bash
   (cd local && for f in *.example.yaml; do cp -n "$f" "${f%.example.yaml}.yaml"; done)
   ```

2. Replace `example.com` with your domain in each `*.values.yaml` file.
3. Set `infisical.projectId` in `local/infisical.yaml` after creating the Infisical project (see [Deployment](../docs/deployment.md)).

## Override order

`helm_release` in [`scripts/lib.sh`](../scripts/lib.sh) appends value files after caller `-f` arguments in this order:

1. `services/infra/infisical-happyhouse.yaml` (when `HELM_INFISICAL=1`).
2. `local/infisical.yaml` (when `HELM_INFISICAL=1` and the file exists).
3. `local/<release>.values.yaml` (when the file exists).

Later `-f` files override earlier files. Charts that render an `InfisicalSecret` fail fast if `infisical.projectId` is empty or still set to the placeholder zero UUID.

## Verify

```bash
helm template jellyarr services/apps/jellyarr -n media -f local/jellyarr.values.yaml | grep 'Host('
```
