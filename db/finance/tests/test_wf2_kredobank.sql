-- WF-2 (Kredobank statement file import): test the atomic load statement.
--
-- The body of pg_temp.wf2_load is the exact statement of the n8n Postgres node.
-- The n8n query parameters are:
--   $1  account.id (int)
--   $2  file location, for example a Google Drive file ID (text)
--   $3  SHA-256 of the file bytes as lowercase hex (text)
--   $4  first statement date (timestamptz)
--   $5  last statement date (timestamptz)
--   $6  JSON array of parsed statement rows (jsonb)
--
-- A file with a known hash writes nothing. A bad row stops the full statement,
-- so the import_source row is not kept.
-- The test uses a synthetic account and deletes its rows at the end.

CREATE FUNCTION pg_temp.expect(cond boolean, msg text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF cond IS NOT TRUE THEN
    RAISE EXCEPTION 'test_wf2_kredobank: %', msg;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.wf2_load(int, text, text, timestamptz, timestamptz, jsonb)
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
  ON CONFLICT (account_id, external_id) WHERE external_id IS NOT NULL DO NOTHING
  RETURNING 1
)
SELECT
  (SELECT id FROM src) AS import_source_id,
  (SELECT count(*) FROM ins) AS inserted,
  (SELECT count(*) FROM r) AS parsed;
$sql$;

-- Synthetic account for this test.
INSERT INTO account (bank_id, iban, name, currency)
SELECT id, 'UA000000000000000000000000301', 'WF-2 Test Kredo', 'UAH'
FROM bank
WHERE code = 'kredobank'
RETURNING id AS acct \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf2-test');

SELECT encode(digest('wf2-statement-january', 'sha256'), 'hex') AS sha_jan,
       encode(digest('wf2-statement-january-reexport', 'sha256'), 'hex') AS sha_reexport,
       encode(digest('wf2-statement-bad', 'sha256'), 'hex') AS sha_bad \gset

-- (a) Happy path: 1 import_source row and all 3 rows with pending = false.
SELECT import_source_id AS jan_src, inserted, parsed
FROM pg_temp.wf2_load(
  :acct, 'gdrive://example-file-january', :'sha_jan',
  '2026-01-01T00:00:00+02:00', '2026-01-31T23:59:59+02:00',
  '[
    {"external_id": "kredo-wf2-1", "transaction_date": "2026-01-03", "booked_at": "2026-01-02T10:00:00+02:00",
     "amount_minor": -25000, "description": "EXAMPLE SHOP", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-2", "transaction_date": "2026-01-10", "booked_at": "2026-01-09T14:30:00+02:00",
     "amount_minor": -52000, "original_amount_minor": -4500, "original_currency": "PLN",
     "description": "EXAMPLE MARKET", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-3", "transaction_date": "2026-01-15", "booked_at": null,
     "amount_minor": 1000000, "description": "Transfer in", "payee": null, "notes": "Top-up"}
  ]'
) \gset

SELECT pg_temp.expect(:jan_src IS NOT NULL, '(a) expected an import_source id');
SELECT pg_temp.expect(:inserted = 3 AND :parsed = 3,
                      format('(a) expected 3 inserted of 3 parsed, got %s of %s', :inserted, :parsed));
SELECT pg_temp.expect(count(*) = 1, '(a) expected 1 import_source row')
FROM import_source WHERE account_id = :acct;
SELECT pg_temp.expect(count(*) = 3 AND bool_and(pending = false) AND bool_and(import_source_id = :jan_src),
                      '(a) expected 3 rows with pending = false linked to the import_source')
FROM transaction WHERE account_id = :acct;

-- (b) Byte-identical duplicate: no import_source id and no inserted rows.
SELECT (import_source_id IS NULL) AS dup_src_is_null, inserted, parsed
FROM pg_temp.wf2_load(
  :acct, 'gdrive://example-file-january-copy', :'sha_jan',
  '2026-01-01T00:00:00+02:00', '2026-01-31T23:59:59+02:00',
  '[
    {"external_id": "kredo-wf2-1", "transaction_date": "2026-01-03", "booked_at": "2026-01-02T10:00:00+02:00",
     "amount_minor": -25000, "description": "EXAMPLE SHOP", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-2", "transaction_date": "2026-01-10", "booked_at": "2026-01-09T14:30:00+02:00",
     "amount_minor": -52000, "original_amount_minor": -4500, "original_currency": "PLN",
     "description": "EXAMPLE MARKET", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-3", "transaction_date": "2026-01-15", "booked_at": null,
     "amount_minor": 1000000, "description": "Transfer in", "payee": null, "notes": "Top-up"}
  ]'
) \gset

SELECT pg_temp.expect(:'dup_src_is_null'::boolean, '(b) expected import_source_id IS NULL for a duplicate file');
SELECT pg_temp.expect(:inserted = 0 AND :parsed = 3,
                      format('(b) expected 0 inserted of 3 parsed, got %s of %s', :inserted, :parsed));
SELECT pg_temp.expect(count(*) = 1, '(b) expected still 1 import_source row')
FROM import_source WHERE account_id = :acct;
SELECT pg_temp.expect(count(*) = 3, '(b) expected still 3 transaction rows')
FROM transaction WHERE account_id = :acct;

-- (c) Overlapping re-export: a different hash, 2 known rows and 2 new rows.
SELECT import_source_id AS reexport_src, inserted, parsed
FROM pg_temp.wf2_load(
  :acct, 'gdrive://example-file-january-reexport', :'sha_reexport',
  '2026-01-10T00:00:00+02:00', '2026-02-05T23:59:59+02:00',
  '[
    {"external_id": "kredo-wf2-2", "transaction_date": "2026-01-10", "booked_at": "2026-01-09T14:30:00+02:00",
     "amount_minor": -52000, "original_amount_minor": -4500, "original_currency": "PLN",
     "description": "EXAMPLE MARKET", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-3", "transaction_date": "2026-01-15", "booked_at": null,
     "amount_minor": 1000000, "description": "Transfer in", "payee": null, "notes": "Top-up"},
    {"external_id": "kredo-wf2-4", "transaction_date": "2026-02-01", "booked_at": "2026-01-31T20:00:00+02:00",
     "amount_minor": -7000, "description": "EXAMPLE CAFE", "payee": "EXAMPLE"},
    {"external_id": "kredo-wf2-5", "transaction_date": "2026-02-03", "booked_at": "2026-02-03T08:45:00+02:00",
     "amount_minor": -15000, "description": "EXAMPLE PHARMACY", "payee": "EXAMPLE"}
  ]'
) \gset

SELECT pg_temp.expect(:reexport_src IS NOT NULL AND :reexport_src <> :jan_src,
                      '(c) expected a new import_source id for the re-export');
SELECT pg_temp.expect(:inserted = 2 AND :parsed = 4 AND :inserted < :parsed,
                      format('(c) expected 2 inserted of 4 parsed, got %s of %s', :inserted, :parsed));
SELECT pg_temp.expect(count(*) = 5, '(c) expected 5 transaction rows in total')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(count(*) FILTER (WHERE import_source_id = :jan_src) = 3
                      AND count(*) FILTER (WHERE import_source_id = :reexport_src) = 2,
                      '(c) expected known rows to keep the first import_source id')
FROM transaction WHERE account_id = :acct;

-- (d) Bad row (amount_minor = 0): the full statement fails and keeps no import_source row.
DO $$
DECLARE
  v_acct   int;
  v_sha    text := encode(digest('wf2-statement-bad', 'sha256'), 'hex');
  v_failed boolean := false;
  v_count  int;
BEGIN
  SELECT id INTO v_acct FROM account WHERE iban = 'UA000000000000000000000000301';

  BEGIN
    PERFORM *
    FROM pg_temp.wf2_load(
      v_acct, 'gdrive://example-file-bad', v_sha,
      '2026-02-01T00:00:00+02:00', '2026-02-28T23:59:59+02:00',
      '[
        {"external_id": "kredo-wf2-6", "transaction_date": "2026-02-10", "booked_at": null,
         "amount_minor": -9900, "description": "EXAMPLE GOOD ROW", "payee": null},
        {"external_id": "kredo-wf2-7", "transaction_date": "2026-02-11", "booked_at": null,
         "amount_minor": 0, "description": "EXAMPLE BAD ROW", "payee": null}
      ]'::jsonb
    );
  EXCEPTION
    WHEN check_violation THEN
      v_failed := true;
  END;

  IF NOT v_failed THEN
    RAISE EXCEPTION 'test_wf2_kredobank: (d) expected check_violation for amount_minor = 0';
  END IF;

  SELECT count(*) INTO v_count
  FROM import_source
  WHERE account_id = v_acct AND content_sha256 = decode(v_sha, 'hex');
  IF v_count <> 0 THEN
    RAISE EXCEPTION 'test_wf2_kredobank: (d) expected 0 import_source rows after failure, got %', v_count;
  END IF;

  SELECT count(*) INTO v_count
  FROM transaction
  WHERE account_id = v_acct AND external_id IN ('kredo-wf2-6', 'kredo-wf2-7');
  IF v_count <> 0 THEN
    RAISE EXCEPTION 'test_wf2_kredobank: (d) expected 0 transaction rows after failure, got %', v_count;
  END IF;
END;
$$;

-- After the failure, a corrected file with the same hash loads correctly.
SELECT import_source_id AS fixed_src, inserted, parsed
FROM pg_temp.wf2_load(
  :acct, 'gdrive://example-file-bad', :'sha_bad',
  '2026-02-01T00:00:00+02:00', '2026-02-28T23:59:59+02:00',
  '[
    {"external_id": "kredo-wf2-6", "transaction_date": "2026-02-10", "booked_at": null,
     "amount_minor": -9900, "description": "EXAMPLE GOOD ROW", "payee": null}
  ]'
) \gset

SELECT pg_temp.expect(:fixed_src IS NOT NULL AND :inserted = 1 AND :parsed = 1,
                      '(d) expected the hash to stay free after the failed load');

-- Remove the synthetic rows so that later tests start from the seed state.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM import_source WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
