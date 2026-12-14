-- WF-1 (Monobank API import): test the atomic upsert statement.
--
-- The body of pg_temp.wf1_upsert is the exact statement of the n8n Postgres node.
-- The n8n query parameters are:
--   $1  account.id (int)
--   $2  period start of the statement request (timestamptz)
--   $3  period end of the statement request (timestamptz)
--   $4  JSON array of normalized statement rows (jsonb)
--
-- The statement writes an import_source row only when at least one row is new or
-- changed. An update keeps the import_source_id of the first import.
-- The test uses a synthetic account and deletes its rows at the end.

CREATE FUNCTION pg_temp.expect(cond boolean, msg text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF cond IS NOT TRUE THEN
    RAISE EXCEPTION 'test_wf1_monobank: %', msg;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.wf1_upsert(int, timestamptz, timestamptz, jsonb)
RETURNS TABLE (import_source_id bigint, received bigint, inserted bigint, updated bigint)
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
changed AS (
  SELECT i.*
  FROM incoming i
  LEFT JOIN transaction t
    ON t.account_id = $1::int
   AND t.external_id = i.external_id
  WHERE t.id IS NULL
     OR (t.transaction_date, t.booked_at, t.amount_minor, t.original_amount_minor,
         t.original_currency, t.description, t.payee, t.notes, t.pending)
        IS DISTINCT FROM
        (i.transaction_date, i.booked_at, i.amount_minor, i.original_amount_minor,
         i.original_currency, i.description, i.payee, i.notes, i.pending)
),
src AS (
  INSERT INTO import_source (account_id, kind, location, period_start, period_end)
  SELECT $1::int, 'api', 'https://api.monobank.ua/personal/statement', $2::timestamptz, $3::timestamptz
  WHERE EXISTS (SELECT 1 FROM changed)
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
  (SELECT count(*) FROM written WHERE NOT is_insert) AS updated;
$sql$;

-- Synthetic account for this test.
INSERT INTO account (bank_id, external_id, iban, name, currency, actual_budget_id, actual_account_id)
SELECT id, 'mono-wf1-test', 'UA000000000000000000000000201', 'WF-1 Test Mono', 'UAH',
       '00000000-0000-0000-0000-000000000000', 'actual-account-wf1-test'
FROM bank
WHERE code = 'monobank'
RETURNING id AS acct \gset

-- (a) Initial import: 1 import_source row and 3 transaction rows.
SELECT import_source_id AS first_src, received, inserted, updated
FROM pg_temp.wf1_upsert(
  :acct,
  '2026-01-01T00:00:00+02:00',
  '2026-01-08T00:00:00+02:00',
  '[
    {"external_id": "wf1-a", "transaction_date": "2026-01-05", "booked_at": "2026-01-05T09:15:00+02:00",
     "amount_minor": -12000, "description": "Coffee", "payee": null, "notes": null, "pending": true},
    {"external_id": "wf1-b", "transaction_date": "2026-01-06", "booked_at": "2026-01-06T12:00:00+02:00",
     "amount_minor": -45000, "original_amount_minor": -1000, "original_currency": "USD",
     "description": "EXAMPLE STORE", "payee": "EXAMPLE", "notes": null, "pending": false},
    {"external_id": "wf1-c", "transaction_date": "2026-01-07", "booked_at": "2026-01-07T18:30:00+02:00",
     "amount_minor": 500000, "description": "Salary", "payee": null, "notes": "January", "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:first_src IS NOT NULL, '(a) expected an import_source id');
SELECT pg_temp.expect(:received = 3 AND :inserted = 3 AND :updated = 0,
                      format('(a) expected 3/3/0, got %s/%s/%s', :received, :inserted, :updated));
SELECT pg_temp.expect(count(*) = 1, '(a) expected 1 import_source row')
FROM import_source WHERE account_id = :acct;
SELECT pg_temp.expect(count(*) = 3 AND bool_and(import_source_id = :first_src),
                      '(a) expected 3 transaction rows linked to the first import_source')
FROM transaction WHERE account_id = :acct;

-- WF-3 pushes the rows to Actual Budget and marks them synced.
UPDATE transaction SET actual_synced_at = now() WHERE account_id = :acct;

SELECT string_agg(external_id || '=' || ctid::text || '@' || updated_at::text, ',' ORDER BY external_id) AS snapshot_before
FROM transaction WHERE account_id = :acct \gset

-- (b) Identical replay: no import_source row, no update, actual_synced_at stays.
SELECT (import_source_id IS NULL) AS replay_src_is_null, received, inserted, updated
FROM pg_temp.wf1_upsert(
  :acct,
  '2026-01-01T00:00:00+02:00',
  '2026-01-08T00:00:00+02:00',
  '[
    {"external_id": "wf1-a", "transaction_date": "2026-01-05", "booked_at": "2026-01-05T09:15:00+02:00",
     "amount_minor": -12000, "description": "Coffee", "payee": null, "notes": null, "pending": true},
    {"external_id": "wf1-b", "transaction_date": "2026-01-06", "booked_at": "2026-01-06T12:00:00+02:00",
     "amount_minor": -45000, "original_amount_minor": -1000, "original_currency": "USD",
     "description": "EXAMPLE STORE", "payee": "EXAMPLE", "notes": null, "pending": false},
    {"external_id": "wf1-c", "transaction_date": "2026-01-07", "booked_at": "2026-01-07T18:30:00+02:00",
     "amount_minor": 500000, "description": "Salary", "payee": null, "notes": "January", "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:'replay_src_is_null'::boolean, '(b) expected no import_source id on replay');
SELECT pg_temp.expect(:received = 3 AND :inserted = 0 AND :updated = 0,
                      format('(b) expected 3/0/0, got %s/%s/%s', :received, :inserted, :updated));
SELECT pg_temp.expect(count(*) = 1, '(b) expected still 1 import_source row')
FROM import_source WHERE account_id = :acct;
SELECT pg_temp.expect(
  string_agg(external_id || '=' || ctid::text || '@' || updated_at::text, ',' ORDER BY external_id) = :'snapshot_before',
  '(b) expected no row version change on replay')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(bool_and(actual_synced_at IS NOT NULL), '(b) expected actual_synced_at to stay set')
FROM transaction WHERE account_id = :acct;

-- (c) Hold settles (pending true -> false, amount changes) and one new row arrives.
SELECT import_source_id AS settle_src, received, inserted, updated
FROM pg_temp.wf1_upsert(
  :acct,
  '2026-01-05T00:00:00+02:00',
  '2026-01-09T00:00:00+02:00',
  '[
    {"external_id": "wf1-a", "transaction_date": "2026-01-05", "booked_at": "2026-01-05T09:15:00+02:00",
     "amount_minor": -11850, "description": "Coffee", "payee": null, "notes": null, "pending": false},
    {"external_id": "wf1-b", "transaction_date": "2026-01-06", "booked_at": "2026-01-06T12:00:00+02:00",
     "amount_minor": -45000, "original_amount_minor": -1000, "original_currency": "USD",
     "description": "EXAMPLE STORE", "payee": "EXAMPLE", "notes": null, "pending": false},
    {"external_id": "wf1-d", "transaction_date": "2026-01-08", "booked_at": "2026-01-08T08:00:00+02:00",
     "amount_minor": -3000, "description": "Metro", "payee": null, "notes": null, "pending": true}
  ]'
) \gset

SELECT pg_temp.expect(:settle_src IS NOT NULL AND :settle_src <> :first_src,
                      '(c) expected a new import_source id for the changed rows');
SELECT pg_temp.expect(:received = 3 AND :inserted = 1 AND :updated = 1,
                      format('(c) expected 3/1/1, got %s/%s/%s', :received, :inserted, :updated));
SELECT pg_temp.expect(
  pending = false AND amount_minor = -11850 AND import_source_id = :first_src AND actual_synced_at IS NULL,
  '(c) expected settled row with original import_source_id and cleared actual_synced_at')
FROM transaction WHERE account_id = :acct AND external_id = 'wf1-a';
SELECT pg_temp.expect(actual_synced_at IS NOT NULL, '(c) expected unchanged row to stay synced')
FROM transaction WHERE account_id = :acct AND external_id = 'wf1-b';
SELECT pg_temp.expect(import_source_id = :settle_src AND actual_synced_at IS NULL,
                      '(c) expected new row linked to the new import_source')
FROM transaction WHERE account_id = :acct AND external_id = 'wf1-d';
SELECT pg_temp.expect(count(*) = 2, '(c) expected settled and new rows in v_actual_pending')
FROM v_actual_pending WHERE account = 'actual-account-wf1-test';

-- Remove the synthetic rows so that later tests start from the seed state.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM import_source WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
