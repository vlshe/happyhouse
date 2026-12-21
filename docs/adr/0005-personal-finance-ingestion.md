# ADR 0005: Personal finance ingestion with n8n

- **Status:** Accepted
- **Date:** 2026-12-13

## Context

Bank data must reach Actual Budget without manual entry. Monobank has a personal HTTP API. Kredobank gives only statement files (`xlsx` and `pdf`). The cluster has little spare RAM, so the design must use `n8n` ([ADR 0004](0004-n8n-workflow-automation.md)) and the shared PostgreSQL.

## Decision

### 1. Decoupled workflows with one manual onboarding workflow

Use four scheduled workflows that share only the `finance` database. A failure in one workflow does not stop the others.

- `WF-1` fetches Monobank statements daily at 06:00.
- `WF-2` loads Kredobank files from Google Drive every 15 minutes.
- `WF-3` syncs pending transactions to Actual Budget every 15 minutes.
- `WF-4` loads Monobank statement files (`pdf`, `xls`, `xlsx`, `csv`) from Google Drive every 15 minutes.

Add the manual workflow `WF-0`. It reads the Monobank client info and creates the Monobank accounts. The workflow files are in [`services/apps/n8n/workflows/finance`](../../services/apps/n8n/workflows/finance). Each file has `active: false`. The owner activates them after the import.

### 2. Stateless parser services

Run [`services/apps/monobank-parser`](../../services/apps/monobank-parser) and [`services/apps/kredobank-parser`](../../services/apps/kredobank-parser) as separate `ClusterIP` services in namespace `n8n`. Each service runs its own parser image and depends on no other parser. The `monobank-parser` repository holds the Monobank API source and builds `ghcr.io/example/monobank-parser-api`. The `kredobank-parser` repository holds the Kredobank API source and builds `ghcr.io/example/kredobank-parser-api`. The Monobank service exposes `POST /v1/monobank/parse` (`pdf`, `xls`, `xlsx`, `csv`) with raw file bytes as the request body. The Kredobank service exposes `POST /v1/kredobank/parse` (`xlsx`, `pdf`) with raw file bytes as the request body. Each service checks magic bytes, limits the body to 10 MiB, bounds concurrent uploads, and enforces a parse timeout. Each computes the SHA-256 of the body and returns it with the parsed rows. Each keeps no state. A `NetworkPolicy` allows ingress only from the `n8n` main pod.

### 3. Atomic single-statement loads and cross-source deduplication

Each load is one SQL statement with common table expressions (CTEs). The statement writes the `import_source` row and the `transaction` rows together. A failed statement leaves no partial import.

- Duplicate files: `import_source` has a unique index on `(account_id, content_sha256)`.
- Duplicate rows: `transaction` has a unique index on `(account_id, external_id)` and an index on `(account_id, booked_at)`.
- Kredobank rows use the `external_id` value `posted_date:doc_number`.
- Monobank API rows use the Monobank statement item ID as `external_id`. `WF-1` adopts any matching `mono:%` file row on `(account_id, booked_at, amount_minor)` before inserting, so `id`, `uid`, and the original `import_source_id` stay stable. Adoption copies the API fields into the row. A material change requeues the Actual sync targets. `WF-1` updates a row only when a value changed. `WF-1` locks the target rows in ascending `id` order before it writes, the same order `WF-3` uses to acknowledge rows, so the two workflows cannot deadlock.
- Monobank API coverage: a complete response, including an empty or unchanged response, records one `api` `import_source` row for its window unless existing rows already cover the window. A capped response (500 items) records no coverage and splits into two child windows. The manual backfill treats a window as covered when the union of the recorded `api` windows of the account contains it. Scheduled daily refreshes do not depend on coverage.
- Monobank file rows use a deterministic `mono:...` `external_id`. `WF-4` resolves PDF/XLS/XLSX files by `(bank, iban, currency)` and CSV files by explicit folder binding or unique `(bank, currency)`. `WF-4` skips rows where `(account_id, booked_at, amount_minor)` already exists in `transaction`.

### 4. Scheduled sync with an optimistic concurrency guard

`WF-3` runs every 15 minutes. It selects rows from the view `v_actual_pending` together with `target_id` and `updated_at::text`. Each bank account can map to one or more Actual Budget targets in `account_actual_target`. `WF-3` sends rows to the Actual HTTP API in batches of at most 100 rows per `(actual_budget_id, account)`. It then inserts rows into `transaction_actual_sync` only where `transaction.updated_at` still equals the selected value. A row that changed during the sync stays pending and goes out in the next run.

### 5. Non-UUID placeholder tokens in workflow JSON

Tracked workflow files hold `__KEY__` tokens for credential IDs and Google Drive folder IDs. The file `local/n8n-finance.yaml` (gitignored) holds the values. [`scripts/n8n-workflows.sh`](../../scripts/n8n-workflows.sh) replaces the tokens at import time and replaces the real values with tokens at export time. The `check` command rejects any UUID that is not the zero placeholder. n8n keeps its credentials encrypted in its own database ([Secrets](../secrets.md#n8n-finance-credentials)).

### 6. Finance database as a Crossplane tenant

Add the tenant `finance` to [`services/infra/postgresql-operator/values.yaml`](../../services/infra/postgresql-operator/values.yaml). Apply the schema with [`scripts/migrate-finance-db.sh`](../../scripts/migrate-finance-db.sh). The script runs a one-shot `dbmate` Job. The nightly `postgresql` backup includes the `finance` database.

### 7. Planned Firefly III delivery

The approved design adds one-way delivery from the finance ledger to Firefly III. This delivery is not yet live.

- Flag bank corrections for manual review. Do not update existing Firefly III transactions automatically.
- Deliver transactions regardless of `pending` status. Monobank API keeps `hold: true` permanently on some historical transactions.
- Deliver the full ledger history for mapped accounts.
- Deliver transfer sides as separate transactions.
- Require the owner to activate the workflow manually.
- Do not synchronize deletions.
- Preserve delivery state during rollback.
- Keep one shared delivery table, `transaction_actual_sync`, for Actual Budget and Firefly III.
  - Its `status` column holds `reserved`, `dispatched`, `synced`, or `review`.
  - A `reserved` row means no destination request started, so the workflow can release it.
  - A `dispatched` row means a request may be in flight, so the workflow never releases it automatically.
  - A `synced` row stores the confirmed remote transaction identifiers.
  - A `review` row stores a failure reason for manual handling.

Firefly III deletes a split when an update omits its journal ID. A concurrent split edit can therefore lose data between a check and an update. An isolated test found that Firefly III 6.7.21 accepts an update with an invalid `If-Match` header. For this reason, the workflow flags bank corrections for manual review instead of updating transactions. See the [Firefly III API guidance](https://docs.firefly-iii.org/references/firefly-iii/api/specials/).

## Consequences

- A new bank needs a new parser route and a new intake workflow. The database and `WF-3` do not change.
- `WF-1` reads at most 31 days back. A Monobank hold cancelled after more than 31 days stays `pending`.
- n8n `3.5.5` limits the native retry wait to 5 seconds. `WF-1` cannot wait 61 seconds between retries after HTTP `429`. The owner runs `WF-1` again by hand.
- The parser image uses `PyMuPDF` under AGPL-3.0. See [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md).
