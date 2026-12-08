---
name: commit
description: ALWAYS use this skill when committing code changes — never commit directly without it. Creates commits in conventional commit format with optional spec references. Trigger on any commit, git commit, save changes, or commit message task.
---

# Commit Messages

Follow these conventions when creating commits in this repository.

Attribution: adapted from the Sentry `commit` skill (Apache-2.0). See `THIRD_PARTY_NOTICES.md` for license details and local changes.

## Prerequisites

Check the current branch before committing:

```bash
git branch --show-current
```

If you are on `main` or `master`, create a feature branch first unless the user explicitly asked to commit to `main`. Name feature branches after the spec folder (for example `022-feature-name` via `speckit-git-feature`).

## Format

```text
<type>(<scope>): <subject>

<body>

<footer>
```

Keep all lines under 100 characters. Scope and footer are optional.

## Commit Types

| Type | Purpose |
|---|---|
| `feat` | New feature |
| `fix` | Bug fix |
| `ref` | Refactoring (no behavior change) |
| `perf` | Performance improvement |
| `docs` | Documentation only |
| `test` | Test additions or corrections |
| `build` | Build system or dependencies |
| `ci` | CI configuration |
| `chore` | Maintenance tasks |
| `style` | Code formatting (no logic change) |
| `meta` | Repository metadata |
| `license` | License changes |

## Subject and Body Rules

- Use imperative, present tense ("Add feature", not "Added feature").
- Capitalize the first letter of the subject and omit a trailing period (max 70 characters).
- Explain **what** and **why** in the body, not how.

## Footer References

- **Active Spec (`SDD-NNN`):** When committing work for an active feature folder in `specs/NNN-name/`, include `SDD-NNN` in the footer. Omit `SDD-NNN` when no spec folder applies (maintenance, bugfixes, CI, or documentation updates).
- **Issue References:** Use `Fixes #123` or `Refs #123` when applicable.

## Examples

### Feature with active spec

```text
feat(apps): Add qBittorrent deployment to media stack

Deploy qBittorrent in the media namespace with dynamic NFS config
storage and downloads subPath mount behind Traefik IngressRoute.

SDD-021
```

### Maintenance fix without a spec

```text
fix(scripts): Evaluate KUBE_CONTEXT after loading .env

Move context flag construction into kube and helm_release so setting
KUBE_CONTEXT inside .env takes effect.
```

## Principles

- Keep each commit focused, atomic, and independently reviewable.
- Leave the repository in a passing state after each commit.

## References

- [Sentry Commit Messages](https://develop.sentry.dev/engineering-practices/commit-messages/) (source of this convention)
