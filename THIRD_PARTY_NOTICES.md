# Third-party notices

The [MIT license](LICENSE) covers code written for this repository.
Vendored third-party files keep their upstream licenses listed below.

## k3s-ansible

| Item | Value |
|---|---|
| Location | [`ansible/k3s-ansible/`](ansible/k3s-ansible/README.md) |
| Upstream | `k3s-io/k3s-ansible` |
| License | Apache License 2.0 ([`ansible/k3s-ansible/LICENSE`](ansible/k3s-ansible/LICENSE)) |

Local modifications are listed in [`ansible/k3s-ansible/README.md`](ansible/k3s-ansible/README.md).
[`ansible/k3s-ansible/galaxy.yml`](ansible/k3s-ansible/galaxy.yml) retains the unmodified upstream author list (including three `gmail.com` addresses) to preserve attribution.

## Spec Kit

| Item | Value |
|---|---|
| Location | `.specify/` and `.agents/skills/speckit-*` |
| Upstream | `github/spec-kit` |
| License | MIT |

Local modifications:

- `.specify/memory/constitution.md` defines the architectural rules of this repository.
- Only one agent integration (`.agents/skills/`) is kept; PowerShell git extension scripts are removed.

## Sentry commit skill

| Item | Value |
|---|---|
| Location | [`.agents/skills/commit/SKILL.md`](.agents/skills/commit/SKILL.md) |
| Upstream | Sentry `commit` agent skill |
| License | Apache License 2.0 (same license text as [`ansible/k3s-ansible/LICENSE`](ansible/k3s-ansible/LICENSE)) |

Local modifications:

- Adapted scope and examples to this repository and GitHub issue numbers.
- Made the `SDD-NNN` footer optional when no active spec folder applies.
- Removed the `Co-Authored-By` AI attribution section.

## PyMuPDF

| Item | Value |
|---|---|
| Location | `monobank-parser` and `kredobank-parser` repositories (`pymupdf`, used by the `monobank-parser-api` and `kredobank-parser-api` images) |
| Upstream | `pymupdf/PyMuPDF` |
| License | GNU AGPL-3.0 (Artifex commercial license available) |

The `monobank-parser-api` and `kredobank-parser-api` images install `PyMuPDF` at build time. The `monobank-parser` and `kredobank-parser` charts deploy these images. Both services are internal to the cluster (`ClusterIP`). The repository does not vendor the library.

## External software installed at deploy time

Helm charts, container images, Terraform providers, and K3s binaries are fetched at deploy time and keep their respective upstream licenses. See the [service catalog](docs/service-catalog.md).
