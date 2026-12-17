-- Cross-source deduplication between WF-1 (Monobank API) and WF-4 (Monobank file intake).
--
-- Verifies both overlap directions with stable transaction.uid:
--   1. API (WF-1) first, then file intake (WF-4): WF-4 skips the existing
--      (account_id, booked_at, amount_minor) row and keeps uid and API external_id.
--   2. File intake (WF-4) first, then API (WF-1): WF-1 adopts the matching mono:%
--      row, copies the API fields and the API ID, and keeps id, uid, and provenance.
--      Identical material fields keep the Actual sync state. A changed material
--      field clears it.

CREATE FUNCTION pg_temp.expect(cond boolean, msg text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF cond IS NOT TRUE THEN
    RAISE EXCEPTION 'test_monobank_cross_source: %', msg;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.wf1_upsert_adopt(int, timestamptz, timestamptz, jsonb)
RETURNS TABLE (import_source_id bigint, received bigint, inserted bigint, updated bigint, adopted bigint)
LANGUAGE sql
AS $sql$
WITH incoming AS (
  SELECT *
  FROM jsonb_to_recordset($4::jsonb) AS x (
    external_id           text,
    transaction_date      date,
    booked_at             timestamptz,
    amount_minor          bigint,
    original_amount_minor bigint,
    original_currency     char(3),
    description           text,
    payee                 text,
    notes                 text,
    pending               boolean
  )
),
locked AS MATERIALIZED (
  SELECT t.id
  FROM transaction t
  WHERE t.account_id = $1::int
    AND (
      t.external_id IN (SELECT i.external_id FROM incoming i)
      OR (
        t.external_id LIKE 'mono:%'
        AND EXISTS (
          SELECT 1
          FROM incoming i
          WHERE i.booked_at = t.booked_at
            AND i.amount_minor = t.amount_minor
        )
      )
    )
  ORDER BY t.id
  FOR UPDATE OF t
),
lock_gate AS MATERIALIZED (
  SELECT count(*) AS locked_rows FROM locked
),
unmatched_incoming AS (
  SELECT
    i.external_id,
    i.transaction_date,
    i.booked_at,
    i.amount_minor,
    i.original_amount_minor,
    i.original_currency,
    i.description,
    i.payee,
    i.notes,
    i.pending,
    row_number() OVER (PARTITION BY i.booked_at, i.amount_minor ORDER BY i.external_id) AS rn
  FROM incoming i
  WHERE NOT EXISTS (
    SELECT 1
    FROM transaction t
    WHERE t.account_id = $1::int
      AND t.external_id = i.external_id
  )
),
mono_candidates AS (
  SELECT
    t.id,
    t.booked_at,
    t.amount_minor,
    row_number() OVER (PARTITION BY t.booked_at, t.amount_minor ORDER BY t.id) AS rn
  FROM transaction t
  WHERE t.account_id = $1::int
    AND t.external_id LIKE 'mono:%'
),
adopted AS (
  UPDATE transaction t
  SET external_id           = m.external_id,
      transaction_date      = m.transaction_date,
      booked_at             = m.booked_at,
      amount_minor          = m.amount_minor,
      original_amount_minor = m.original_amount_minor,
      original_currency     = m.original_currency,
      description           = m.description,
      payee                 = m.payee,
      notes                 = m.notes,
      pending               = m.pending
  FROM (
    SELECT
      c.id, u.external_id, u.transaction_date, u.booked_at, u.amount_minor,
      u.original_amount_minor, u.original_currency, u.description, u.payee,
      u.notes, u.pending
    FROM mono_candidates c
    JOIN unmatched_incoming u
      ON u.booked_at = c.booked_at
     AND u.amount_minor = c.amount_minor
     AND u.rn = c.rn
  ) m
  CROSS JOIN lock_gate g
  WHERE t.id = m.id
  RETURNING t.id, t.external_id
),
changed AS (
  SELECT i.*
  FROM incoming i
  LEFT JOIN transaction t
    ON t.account_id = $1::int
   AND t.external_id = i.external_id
  WHERE i.external_id NOT IN (SELECT external_id FROM adopted)
    AND (
      t.id IS NULL
      OR (t.transaction_date, t.booked_at, t.amount_minor, t.original_amount_minor,
          t.original_currency, t.description, t.payee, t.notes, t.pending)
         IS DISTINCT FROM
         (i.transaction_date, i.booked_at, i.amount_minor, i.original_amount_minor,
          i.original_currency, i.description, i.payee, i.notes, i.pending)
    )
),
src AS (
  INSERT INTO import_source (account_id, kind, location, period_start, period_end)
  SELECT $1::int, 'api', 'https://api.monobank.ua/personal/statement', $2::timestamptz, $3::timestamptz
  WHERE EXISTS (SELECT 1 FROM changed)
     OR EXISTS (SELECT 1 FROM adopted)
     OR NOT EXISTS (
       SELECT 1
       FROM import_source s
       WHERE s.account_id = $1::int
         AND s.kind = 'api'
         AND s.period_start <= $2::timestamptz
         AND s.period_end >= $3::timestamptz
     )
  RETURNING id
),
written AS (
  INSERT INTO transaction (
    account_id, import_source_id, external_id, transaction_date, booked_at,
    amount_minor, original_amount_minor, original_currency,
    description, payee, notes, pending
  )
  SELECT
    $1::int, src.id, c.external_id, c.transaction_date, c.booked_at,
    c.amount_minor, c.original_amount_minor, c.original_currency,
    c.description, c.payee, c.notes, c.pending
  FROM changed c
  CROSS JOIN src
  CROSS JOIN lock_gate g
  ON CONFLICT (account_id, external_id) WHERE external_id IS NOT NULL
  DO UPDATE SET
    transaction_date      = EXCLUDED.transaction_date,
    booked_at             = EXCLUDED.booked_at,
    amount_minor          = EXCLUDED.amount_minor,
    original_amount_minor = EXCLUDED.original_amount_minor,
    original_currency     = EXCLUDED.original_currency,
    description           = EXCLUDED.description,
    payee                 = EXCLUDED.payee,
    notes                 = EXCLUDED.notes,
    pending               = EXCLUDED.pending
  RETURNING (xmax = 0) AS is_insert
)
SELECT
  (SELECT id FROM src) AS import_source_id,
  (SELECT count(*) FROM incoming) AS received,
  (SELECT count(*) FROM written WHERE is_insert) AS inserted,
  (SELECT count(*) FROM written WHERE NOT is_insert) AS updated,
  (SELECT count(*) FROM adopted) AS adopted;
$sql$;

CREATE FUNCTION pg_temp.wf4_load(int, text, text, timestamptz, timestamptz, jsonb)
RETURNS TABLE (import_source_id bigint, inserted bigint, parsed bigint)
LANGUAGE sql
AS $sql$
WITH src AS (
  INSERT INTO import_source (account_id, kind, location, content_sha256, period_start, period_end)
  VALUES ($1::int, 'file', $2::text, decode($3::text, 'hex'), $4::timestamptz, $5::timestamptz)
  ON CONFLICT (account_id, content_sha256) WHERE content_sha256 IS NOT NULL DO NOTHING
  RETURNING id
),
r AS (
  SELECT *
  FROM jsonb_to_recordset($6::jsonb) AS x (
    external_id           text,
    transaction_date      date,
    booked_at             timestamptz,
    amount_minor          bigint,
    original_amount_minor bigint,
    original_currency     char(3),
    description           text,
    payee                 text,
    notes                 text
  )
),
ins AS (
  INSERT INTO transaction (
    account_id, import_source_id, external_id, transaction_date, booked_at,
    amount_minor, original_amount_minor, original_currency,
    description, payee, notes, pending
  )
  SELECT
    $1::int, src.id, r.external_id, r.transaction_date, r.booked_at,
    r.amount_minor, r.original_amount_minor, r.original_currency,
    r.description, r.payee, r.notes, false
  FROM src
  CROSS JOIN r
  WHERE NOT EXISTS (
    SELECT 1
    FROM transaction existing
    WHERE existing.account_id = $1::int
      AND existing.booked_at = r.booked_at
      AND existing.amount_minor = r.amount_minor
  )
  ON CONFLICT (account_id, external_id) WHERE external_id IS NOT NULL DO NOTHING
  RETURNING 1
)
SELECT
  (SELECT id FROM src) AS import_source_id,
  (SELECT count(*) FROM ins) AS inserted,
  (SELECT count(*) FROM r) AS parsed;
$sql$;

-- Synthetic Monobank account for cross-source tests.
INSERT INTO account (bank_id, external_id, iban, name, currency)
SELECT id, 'mono-cross-test', 'UA000000000000000000000000401', 'Cross Source Test Mono', 'UAH'
FROM bank
WHERE code = 'monobank'
RETURNING id AS acct \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-cross-test')
RETURNING id AS target_id \gset

SELECT encode(digest('mono-file-1', 'sha256'), 'hex') AS sha_f1,
       encode(digest('mono-file-2', 'sha256'), 'hex') AS sha_f2 \gset

-- Direction 1: API (WF-1) first, then file intake (WF-4).
SELECT inserted, adopted
FROM pg_temp.wf1_upsert_adopt(
  :acct,
  '2026-03-01T00:00:00+02:00',
  '2026-03-10T00:00:00+02:00',
  '[
    {"external_id": "api-tx-1", "transaction_date": "2026-03-05", "booked_at": "2026-03-05T10:15:00+02:00",
     "amount_minor": -15000, "description": "DEMO CAFE", "payee": null, "notes": null, "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:inserted = 1 AND :adopted = 0, '(1) expected 1 API insert and 0 adopted');

SELECT uid::text AS api_first_uid
FROM transaction
WHERE account_id = :acct AND external_id = 'api-tx-1' \gset

-- WF-4 loads a file containing the same transaction (with mono: external_id) plus one older row.
SELECT inserted, parsed
FROM pg_temp.wf4_load(
  :acct, 'gdrive://mono-file-1', :'sha_f1',
  '2026-02-01T00:00:00+02:00', '2026-03-10T23:59:59+02:00',
  '[
    {"external_id": "mono:1772698500:-15000:85000", "transaction_date": "2026-03-05",
     "booked_at": "2026-03-05T10:15:00+02:00", "amount_minor": -15000, "description": "DEMO CAFE"},
    {"external_id": "mono:1770000000:-25000:100000", "transaction_date": "2026-02-02",
     "booked_at": "2026-02-02T04:40:00+02:00", "amount_minor": -25000, "description": "OLDER FILE ROW"}
  ]'
) \gset

SELECT pg_temp.expect(:inserted = 1 AND :parsed = 2,
                      format('(1) expected 1 inserted of 2 parsed, got %s of %s', :inserted, :parsed));
SELECT pg_temp.expect(count(*) = 2, '(1) expected 2 total rows without duplicate')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(uid::text = :'api_first_uid' AND external_id = 'api-tx-1',
                      '(1) expected API row uid and external_id to stay unchanged')
FROM transaction WHERE account_id = :acct AND booked_at = '2026-03-05T10:15:00+02:00';

-- Direction 2: File intake (WF-4) first, synced to Actual, then API (WF-1) arrives.
SELECT inserted, parsed
FROM pg_temp.wf4_load(
  :acct, 'gdrive://mono-file-2', :'sha_f2',
  '2026-03-11T00:00:00+02:00', '2026-03-15T23:59:59+02:00',
  '[
    {"external_id": "mono:1773300000:-4200:80800", "transaction_date": "2026-03-12",
     "booked_at": "2026-03-12T09:20:00+02:00", "amount_minor": -4200, "description": "FILE FIRST SHOP"}
  ]'
) \gset

SELECT pg_temp.expect(:inserted = 1 AND :parsed = 1, '(2) expected 1 file-first row inserted');

SELECT id AS file_first_id, uid::text AS file_first_uid
FROM transaction
WHERE account_id = :acct AND external_id = 'mono:1773300000:-4200:80800' \gset

-- Mark the file-first row synced in Actual Budget.
INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
VALUES (:file_first_id, :target_id, now());

-- WF-1 fetches the same transaction from Monobank API and adopts the mono:% row.
SELECT inserted, updated, adopted
FROM pg_temp.wf1_upsert_adopt(
  :acct,
  '2026-03-11T00:00:00+02:00',
  '2026-03-15T00:00:00+02:00',
  '[
    {"external_id": "api-tx-adopted", "transaction_date": "2026-03-12", "booked_at": "2026-03-12T09:20:00+02:00",
     "amount_minor": -4200, "description": "FILE FIRST SHOP", "payee": null, "notes": null, "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:inserted = 0 AND :updated = 0 AND :adopted = 1,
                      format('(2) expected 0/0/1, got %s/%s/%s', :inserted, :updated, :adopted));
SELECT pg_temp.expect(count(*) = 3, '(2) expected 3 total rows (no duplicate created)')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(id = :file_first_id AND uid::text = :'file_first_uid' AND external_id = 'api-tx-adopted',
                      '(2) expected adopted row to keep id and uid with new API external_id')
FROM transaction WHERE account_id = :acct AND booked_at = '2026-03-12T09:20:00+02:00';
SELECT pg_temp.expect(count(*) = 1, '(2) expected Actual sync record to stay intact after adoption with identical fields')
FROM transaction_actual_sync WHERE transaction_id = :file_first_id AND target_id = :target_id;

-- Direction 2b: the API row differs in a material field, so adoption copies it and clears the marker.
SELECT inserted FROM pg_temp.wf4_load(
  :acct, 'gdrive://mono-file-3', encode(digest('mono-file-3', 'sha256'), 'hex'),
  '2026-03-16T00:00:00+02:00', '2026-03-18T23:59:59+02:00',
  '[
    {"external_id": "mono:1773650000:-900:70000", "transaction_date": "2026-03-16",
     "booked_at": "2026-03-16T10:00:00+02:00", "amount_minor": -900, "description": "FILE TEXT"}
  ]'
) \gset

SELECT id AS changed_id, uid::text AS changed_uid FROM transaction
WHERE account_id = :acct AND external_id = 'mono:1773650000:-900:70000' \gset

INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
VALUES (:changed_id, :target_id, now());

SELECT adopted FROM pg_temp.wf1_upsert_adopt(
  :acct,
  '2026-03-16T00:00:00+02:00',
  '2026-03-18T00:00:00+02:00',
  '[
    {"external_id": "api-tx-changed", "transaction_date": "2026-03-16", "booked_at": "2026-03-16T10:00:00+02:00",
     "amount_minor": -900, "description": "API TEXT", "payee": "API PAYEE", "notes": null, "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:adopted = 1, '(2b) expected 1 adopted row');
SELECT pg_temp.expect(id = :changed_id AND uid::text = :'changed_uid' AND external_id = 'api-tx-changed'
                      AND description = 'API TEXT' AND payee = 'API PAYEE',
                      '(2b) expected API fields copied with id and uid kept')
FROM transaction WHERE id = :changed_id;
SELECT pg_temp.expect(count(*) = 0, '(2b) expected sync record cleared after a material change')
FROM transaction_actual_sync WHERE transaction_id = :changed_id;

-- Clean up synthetic rows.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM import_source WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
