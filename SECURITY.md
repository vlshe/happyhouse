# Security

## What the repository never holds

- Passwords, API tokens, private keys, and encryption keys.
- The K3s join token and kubeconfig files.
- Terraform state files (`*.tfstate*`), `*.tfvars` files, and plan files.
- Real domain names and real Infisical project IDs.

[`.gitignore`](.gitignore) excludes these files.
Pre-commit scans staged changes with `gitleaks`, and the CI workflow scans the full commit history using [`.gitleaks.toml`](.gitleaks.toml).

## How secrets reach the cluster

| Secret class | Storage on workstation or cluster | Delivery mechanism |
|---|---|---|
| Proxmox API token, VM password, K3s join token | `.env` | `TF_VAR_*` environment variables read by Terraform |
| Root database, Redis, and Infisical keys (Secret Zero) | `.env` | [`scripts/deploy-sec0.sh`](scripts/deploy-sec0.sh) pipes `envsubst` output to `kubectl apply` |
| Application secrets | Infisical in the cluster | `InfisicalSecret` custom resources synced by the Infisical operator |
| Real domain names and Infisical project ID | `local/*.yaml` | Helm `-f` overrides added by [`scripts/lib.sh`](scripts/lib.sh) |

See [Secrets](docs/secrets.md) and [Configuration](docs/configuration.md) for the full input list.

## Safe usage

- Never commit `.env`, `*.tfvars`, `*.tfstate*`, or non-example files under `local/`.
- Run `pre-commit run --all-files` before committing.
- Rotate any credential immediately if it enters git history, even in a private repository.
- Review the known security trade-offs of this private-LAN lab in the [Roadmap](docs/roadmap.md).

## Report a vulnerability

Open the **Security** tab of the GitHub repository. Select **Report a vulnerability** to submit a private report.
Do not include credentials or private network data in public issues.
