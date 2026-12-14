# ADR 0005: Personal finance ingestion with n8n

- **Status:** Accepted
- **Date:** 2026-12-13

## Context

Bank data must reach Actual Budget without manual entry. Monobank has a personal HTTP API. Kredobank gives only statement files (`xlsx` and `pdf`). The cluster has little spare RAM, so the design must use `n8n` ([ADR 0004](0004-n8n-workflow-automation.md)) and the shared PostgreSQL.

## Decision

### 1. Decoupled workflows with one manual onboarding workflow

Use three scheduled workflows that share only the `finance` database. A failure in one workflow does not stop the others.

- `WF-1` fetches Monobank statements daily at 06:00.
- `WF-2` loads Kredobank files from Google Drive every 15 minutes.
- `WF-3` syncs pending transactions to Actual Budget every 15 minutes.

Add the manual workflow `WF-0`. It reads the Monobank client info and creates the Monobank accounts. The workflow files are in [`services/apps/n8n/workflows/finance`](../../services/apps/n8n/workflows/finance). Each file has `active: false`. The owner activates them after the import.

### 2. Stateless parser service

Run [`services/apps/statement-parser`](../../services/apps/statement-parser) as a separate `ClusterIP` service in namespace `n8n`. The chart deploys the `ghcr.io/example/kredobank-parser-api` image. The `kredobank-parser` repository holds the parser source and the image build. The service exposes `POST /v1/kredobank/parse` with the raw file bytes as the request body. The `format` query parameter selects `xlsx` or `pdf`. The service checks the magic bytes and limits the body to 10 MiB. It computes the SHA-256 of the body and returns it with the parsed rows. It keeps no state. A `NetworkPolicy` allows ingress only from the `n8n` main pod.

### 3. Atomic single-statement loads

Each load is one SQL statement with common table expressions (CTEs). The statement writes the `import_source` row and the `transaction` rows together. A failed statement leaves no partial import.

- Duplicate files: `import_source` has a unique index on `(account_id, content_sha256)`.
- Duplicate rows: `transaction` has a unique index on `(account_id, external_id)`.
- Kredobank rows use the `external_id` value `posted_date:doc_number`.
- Monobank rows use the Monobank statement item ID as `external_id`. `WF-1` updates a row only when a value changed.

### 4. Scheduled sync with an optimistic concurrency guard

`WF-3` runs every 15 minutes. It selects rows from the view `v_actual_pending` together with `updated_at::text`. It sends the rows to the Actual HTTP API in batches of at most 100 rows. It then sets `actual_synced_at` only for rows where `updated_at` is still equal to the selected value. A row that changed during the sync stays pending and goes out in the next run.

### 5. Non-UUID placeholder tokens in workflow JSON

Tracked workflow files hold `__KEY__` tokens for credential IDs and Google Drive folder IDs. The file `local/n8n-finance.yaml` (gitignored) holds the values. [`scripts/n8n-workflows.sh`](../../scripts/n8n-workflows.sh) replaces the tokens at import time and replaces the real values with tokens at export time. The `check` command rejects any UUID that is not the zero placeholder. n8n keeps its credentials encrypted in its own database ([Secrets](../secrets.md#n8n-finance-credentials)).

### 6. Finance database as a Crossplane tenant

Add the tenant `finance` to [`services/infra/postgresql-operator/values.yaml`](../../services/infra/postgresql-operator/values.yaml). Apply the schema with [`scripts/migrate-finance-db.sh`](../../scripts/migrate-finance-db.sh). The script runs a one-shot `dbmate` Job. The nightly `postgresql` backup includes the `finance` database.

## Consequences

- A new bank needs a new parser route and a new intake workflow. The database and `WF-3` do not change.
- `WF-1` reads at most 31 days back. A Monobank hold cancelled after more than 31 days stays `pending`.
- n8n `3.5.5` limits the native retry wait to 5 seconds. `WF-1` cannot wait 61 seconds between retries after HTTP `429`. The owner runs `WF-1` again by hand.
- The parser image uses `PyMuPDF` under AGPL-3.0. See [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md).
