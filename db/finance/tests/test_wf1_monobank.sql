-- WF-1 (Monobank API import): test the atomic upsert statement.
--
-- The body of pg_temp.wf1_upsert is the exact statement of the n8n Postgres node.
-- The n8n query parameters are:
--   $1  account.id (int)
--   $2  period start of the statement request (timestamptz)
--   $3  period end of the statement request (timestamptz)
--   $4  JSON array of normalized statement rows (jsonb)
--
-- The statement writes an import_source row when at least one row is new, changed, or
-- adopted, or when no api import_source row already covers the whole request window.
-- A complete response with no rows therefore records coverage once. An update keeps the import_source_id of the first import.
-- Adoption copies the API fields into a matching mono:% file row and keeps id, uid,
-- person_id, and import_source_id. A material change clears the sync records.
--
-- pg_temp.wf1_backfill_windows is the exact statement of the Query Backfill Windows node.
-- It treats a window as covered when the union of the api coverage rows of the account
-- (overlapping and adjacent intervals merged) contains the whole window.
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

CREATE FUNCTION pg_temp.wf1_backfill_windows(timestamptz, timestamptz, int, int[])
RETURNS TABLE (account_id int, external_id text, currency char(3), from_unix bigint, to_unix bigint,
               period_start text, period_end text)
LANGUAGE sql
AS $sql$
WITH ordered AS (
  SELECT
    s.account_id,
    s.period_start,
    s.period_end,
    max(s.period_end) OVER (
      PARTITION BY s.account_id
      ORDER BY s.period_start, s.period_end
      ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
    ) AS prev_end
  FROM import_source s
  WHERE s.kind = 'api'
    AND s.account_id IS NOT NULL
),
grouped AS (
  SELECT
    o.account_id,
    o.period_start,
    o.period_end,
    count(*) FILTER (WHERE o.prev_end IS NULL OR o.period_start > o.prev_end) OVER (
      PARTITION BY o.account_id
      ORDER BY o.period_start, o.period_end
      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS grp
  FROM ordered o
),
coverage AS (
  SELECT g.account_id, min(g.period_start) AS covered_start, max(g.period_end) AS covered_end
  FROM grouped g
  GROUP BY g.account_id, g.grp
)
SELECT
  a.id AS account_id,
  a.external_id,
  a.currency,
  floor(extract(epoch FROM w.win_start))::bigint AS from_unix,
  floor(extract(epoch FROM LEAST(w.win_start + make_interval(days => $3::int), $2::timestamptz)))::bigint AS to_unix,
  to_char(w.win_start AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS period_start,
  to_char(LEAST(w.win_start + make_interval(days => $3::int), $2::timestamptz) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS period_end
FROM account a
JOIN bank b ON b.id = a.bank_id
CROSS JOIN LATERAL generate_series(
  $1::timestamptz,
  $2::timestamptz - interval '1 second',
  make_interval(days => $3::int)
) AS w(win_start)
WHERE b.code = 'monobank'
  AND a.external_id IS NOT NULL
  AND (cardinality($4::int[]) = 0 OR a.id = ANY($4::int[]))
  AND NOT EXISTS (
    SELECT 1
    FROM coverage c
    WHERE c.account_id = a.id
      AND c.covered_start <= w.win_start
      AND c.covered_end >= LEAST(w.win_start + make_interval(days => $3::int), $2::timestamptz)
  )
ORDER BY a.id, w.win_start DESC;
$sql$;

-- Synthetic account for this test.
INSERT INTO account (bank_id, external_id, iban, name, currency)
SELECT id, 'mono-wf1-test', 'UA000000000000000000000000201', 'WF-1 Test Mono', 'UAH'
FROM bank
WHERE code = 'monobank'
RETURNING id AS acct \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf1-test')
RETURNING id AS target_id \gset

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
INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT id, :target_id, now() FROM transaction WHERE account_id = :acct;

SELECT string_agg(external_id || '=' || ctid::text || '@' || updated_at::text, ',' ORDER BY external_id) AS snapshot_before
FROM transaction WHERE account_id = :acct \gset

-- (b) Identical replay: no import_source row, no update, sync rows stay.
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
SELECT pg_temp.expect(count(*) = 3, '(b) expected all 3 sync rows to stay')
FROM transaction_actual_sync WHERE target_id = :target_id;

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
  t.pending = false AND t.amount_minor = -11850 AND t.import_source_id = :first_src AND s.transaction_id IS NULL,
  '(c) expected settled row with original import_source_id and cleared sync record')
FROM transaction t
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = :target_id
WHERE t.account_id = :acct AND t.external_id = 'wf1-a';
SELECT pg_temp.expect(s.transaction_id IS NOT NULL, '(c) expected unchanged row to stay synced')
FROM transaction t
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = :target_id
WHERE t.account_id = :acct AND t.external_id = 'wf1-b';
SELECT pg_temp.expect(t.import_source_id = :settle_src AND s.transaction_id IS NULL,
                      '(c) expected new row linked to the new import_source')
FROM transaction t
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = :target_id
WHERE t.account_id = :acct AND t.external_id = 'wf1-d';
SELECT pg_temp.expect(count(*) = 2, '(c) expected settled and new rows in v_actual_pending')
FROM v_actual_pending WHERE account = 'actual-account-wf1-test';

-- (d) Backfill windows: coverage of the newest windows does not hide older windows.
-- Four newer windows are covered. The older windows must still be returned.
INSERT INTO import_source (account_id, kind, location, period_start, period_end)
SELECT :acct, 'api', 'https://api.monobank.ua/personal/statement', s, s + interval '10 days'
FROM generate_series('2026-02-10T00:00:00Z'::timestamptz, '2026-03-12T00:00:00Z'::timestamptz, interval '10 days') AS g(s);

SELECT pg_temp.expect(count(*) = 4 AND min(period_start) = '2026-01-01T00:00:00Z' AND max(period_start) = '2026-01-31T00:00:00Z',
                      '(d) expected 4 uncovered windows older than 4 covered windows')
FROM pg_temp.wf1_backfill_windows('2026-01-01T00:00:00Z', '2026-03-22T00:00:00Z', 10, '{}')
WHERE external_id = 'mono-wf1-test';

-- (e) A partial child window does not cover its parent window.
DELETE FROM import_source s
WHERE s.account_id = :acct
  AND NOT EXISTS (SELECT 1 FROM transaction t WHERE t.import_source_id = s.id);
INSERT INTO import_source (account_id, kind, location, period_start, period_end)
VALUES (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2026-01-01T00:00:00Z', '2026-01-06T00:00:00Z');

SELECT pg_temp.expect(count(*) = 1 AND min(from_unix) = extract(epoch FROM '2026-01-01T00:00:00Z'::timestamptz)::bigint,
                      '(e) expected the parent window to stay uncovered after partial coverage')
FROM pg_temp.wf1_backfill_windows('2026-01-01T00:00:00Z', '2026-01-11T00:00:00Z', 10, '{}')
WHERE external_id = 'mono-wf1-test';

-- Rows from earlier cases in January stay, so cases (e2) to (e4) use June 2025.
-- (e2) Two adjacent child windows cover the parent window together.
INSERT INTO import_source (account_id, kind, location, period_start, period_end)
VALUES (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2025-06-01T00:00:00Z', '2025-06-06T00:00:00Z'),
       (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2025-06-06T00:00:00Z', '2025-06-11T00:00:00Z');

SELECT pg_temp.expect(count(*) = 0, '(e2) expected adjacent child windows to cover the parent window')
FROM pg_temp.wf1_backfill_windows('2025-06-01T00:00:00Z', '2025-06-11T00:00:00Z', 10, '{}')
WHERE external_id = 'mono-wf1-test';

-- (e3) A union with a gap does not cover the parent window.
DELETE FROM import_source WHERE account_id = :acct AND period_start = '2025-06-06T00:00:00Z';
INSERT INTO import_source (account_id, kind, location, period_start, period_end)
VALUES (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2025-06-07T00:00:00Z', '2025-06-11T00:00:00Z');

SELECT pg_temp.expect(count(*) = 1, '(e3) expected a gap in the union to leave the parent window uncovered')
FROM pg_temp.wf1_backfill_windows('2025-06-01T00:00:00Z', '2025-06-11T00:00:00Z', 10, '{}')
WHERE external_id = 'mono-wf1-test';

-- (e4) Overlapping children cover the parent window together.
DELETE FROM import_source WHERE account_id = :acct AND period_start IN ('2025-06-01T00:00:00Z', '2025-06-07T00:00:00Z');
INSERT INTO import_source (account_id, kind, location, period_start, period_end)
VALUES (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2025-05-31T00:00:00Z', '2025-06-05T00:00:00Z'),
       (:acct, 'api', 'https://api.monobank.ua/personal/statement', '2025-06-04T00:00:00Z', '2025-06-12T00:00:00Z');

SELECT pg_temp.expect(count(*) = 0, '(e4) expected overlapping child windows to cover the parent window')
FROM pg_temp.wf1_backfill_windows('2025-06-01T00:00:00Z', '2025-06-11T00:00:00Z', 10, '{}')
WHERE external_id = 'mono-wf1-test';

DELETE FROM import_source
WHERE account_id = :acct
  AND NOT EXISTS (SELECT 1 FROM transaction t WHERE t.import_source_id = import_source.id);

-- The capped-window split and the one-second failure live in the Normalize node and are
-- checked outside SQL: the node throws before the upsert runs, so no coverage row is written.

-- (g) Adoption with changed API fields copies all fields, clears both targets,
-- and keeps id, uid, person_id, and the original import_source_id.
INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf1-test-2')
RETURNING id AS target2_id \gset

INSERT INTO person (name) VALUES ('wf1-adopt-person') RETURNING id AS adopt_person \gset

INSERT INTO import_source (account_id, kind, location)
VALUES (:acct, 'file', 'gdrive://wf1-adopt') RETURNING id AS file_src \gset

INSERT INTO transaction (account_id, person_id, import_source_id, external_id, transaction_date, booked_at,
                         amount_minor, description, pending)
VALUES (:acct, :adopt_person, :file_src, 'mono:adopt-1', '2026-02-10', '2026-02-10T10:00:00+02:00',
        -7700, 'FILE DESCRIPTION', false),
       (:acct, NULL, :file_src, 'mono:adopt-2', '2026-02-11', '2026-02-11T10:00:00+02:00',
        -8800, 'SAME DESCRIPTION', false)
;

INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT t.id, g.target_id, now()
FROM transaction t
CROSS JOIN (VALUES (:target_id), (:target2_id)) AS g(target_id)
WHERE t.account_id = :acct AND t.external_id LIKE 'mono:adopt-%';

SELECT id AS adopt1_id, uid::text AS adopt1_uid FROM transaction
WHERE account_id = :acct AND external_id = 'mono:adopt-1' \gset
SELECT id AS adopt2_id FROM transaction
WHERE account_id = :acct AND external_id = 'mono:adopt-2' \gset

SELECT import_source_id AS adopt_src, received, inserted, updated, adopted
FROM pg_temp.wf1_upsert(
  :acct,
  '2026-02-09T00:00:00+02:00',
  '2026-02-13T00:00:00+02:00',
  '[
    {"external_id": "api-adopt-1", "transaction_date": "2026-02-10", "booked_at": "2026-02-10T10:00:00+02:00",
     "amount_minor": -7700, "original_amount_minor": -200, "original_currency": "USD",
     "description": "API DESCRIPTION", "payee": "API PAYEE", "notes": "API NOTE", "pending": true},
    {"external_id": "api-adopt-2", "transaction_date": "2026-02-11", "booked_at": "2026-02-11T10:00:00+02:00",
     "amount_minor": -8800, "description": "SAME DESCRIPTION", "payee": null, "notes": null, "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:received = 2 AND :inserted = 0 AND :updated = 0 AND :adopted = 2,
                      format('(g) expected 2/0/0/2, got %s/%s/%s/%s', :received, :inserted, :updated, :adopted));
SELECT pg_temp.expect(:adopt_src IS NOT NULL, '(g) expected an import_source coverage row for an adoption-only response');
SELECT pg_temp.expect(count(*) = 6, '(g) expected 6 transaction rows (no duplicate)')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(
  id = :adopt1_id AND uid::text = :'adopt1_uid' AND person_id = :adopt_person AND import_source_id = :file_src
  AND external_id = 'api-adopt-1' AND transaction_date = '2026-02-10'
  AND booked_at = '2026-02-10T10:00:00+02:00' AND amount_minor = -7700
  AND original_amount_minor = -200 AND original_currency = 'USD'
  AND description = 'API DESCRIPTION' AND payee = 'API PAYEE' AND notes = 'API NOTE' AND pending IS TRUE,
  '(g) expected all API fields copied with id, uid, person_id, and provenance kept')
FROM transaction WHERE id = :adopt1_id;
SELECT pg_temp.expect(count(*) = 0, '(g) expected sync records of both targets cleared after a material change')
FROM transaction_actual_sync WHERE transaction_id = :adopt1_id;

-- (h) Adoption with identical material fields keeps the sync records.
SELECT pg_temp.expect(count(*) = 2, '(h) expected both sync records to stay when adopted fields are identical')
FROM transaction_actual_sync WHERE transaction_id = :adopt2_id;
SELECT pg_temp.expect(external_id = 'api-adopt-2' AND import_source_id = :file_src,
                      '(h) expected adopted external_id with original provenance')
FROM transaction WHERE id = :adopt2_id;

-- (i) Replay of the adopted response: no extra coverage row, no requeue, no duplicate.
INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
VALUES (:adopt1_id, :target_id, now()), (:adopt1_id, :target2_id, now());

SELECT (import_source_id IS NULL) AS adopt_replay_src_is_null, received, inserted, updated, adopted
FROM pg_temp.wf1_upsert(
  :acct,
  '2026-02-09T00:00:00+02:00',
  '2026-02-13T00:00:00+02:00',
  '[
    {"external_id": "api-adopt-1", "transaction_date": "2026-02-10", "booked_at": "2026-02-10T10:00:00+02:00",
     "amount_minor": -7700, "original_amount_minor": -200, "original_currency": "USD",
     "description": "API DESCRIPTION", "payee": "API PAYEE", "notes": "API NOTE", "pending": true},
    {"external_id": "api-adopt-2", "transaction_date": "2026-02-11", "booked_at": "2026-02-11T10:00:00+02:00",
     "amount_minor": -8800, "description": "SAME DESCRIPTION", "payee": null, "notes": null, "pending": false}
  ]'
) \gset

SELECT pg_temp.expect(:'adopt_replay_src_is_null'::boolean AND :inserted = 0 AND :updated = 0 AND :adopted = 0,
                      '(i) expected no extra coverage row and no write on adoption replay');
SELECT pg_temp.expect(count(*) = 6, '(i) expected 6 transaction rows after replay')
FROM transaction WHERE account_id = :acct;
SELECT pg_temp.expect(count(*) = 2, '(i) expected sync records of the adopted row to stay after replay')
FROM transaction_actual_sync WHERE transaction_id = :adopt1_id;

-- (j) A complete response with no rows records coverage once, and a replay adds no row.
SELECT import_source_id AS empty_src, received, inserted, updated, adopted
FROM pg_temp.wf1_upsert(:acct, '2026-04-01T00:00:00Z', '2026-04-08T00:00:00Z', '[]') \gset

SELECT pg_temp.expect(:empty_src IS NOT NULL AND :received = 0 AND :inserted = 0 AND :updated = 0 AND :adopted = 0,
                      '(j) expected a coverage row for an empty complete response');

SELECT (import_source_id IS NULL) AS empty_replay_src_is_null
FROM pg_temp.wf1_upsert(:acct, '2026-04-01T00:00:00Z', '2026-04-08T00:00:00Z', '[]') \gset

SELECT pg_temp.expect(:'empty_replay_src_is_null'::boolean, '(j) expected no second coverage row on replay');
SELECT pg_temp.expect(count(*) = 1, '(j) expected exactly 1 coverage row for the empty window')
FROM import_source
WHERE account_id = :acct AND kind = 'api'
  AND period_start = '2026-04-01T00:00:00Z' AND period_end = '2026-04-08T00:00:00Z';
SELECT pg_temp.expect(count(*) = 0, '(j) expected the empty window to leave the backfill list')
FROM pg_temp.wf1_backfill_windows('2026-04-01T00:00:00Z', '2026-04-08T00:00:00Z', 7, '{}')
WHERE external_id = 'mono-wf1-test';

-- (k) An unchanged response in a new window records coverage once.
SELECT import_source_id AS unchanged_src
FROM pg_temp.wf1_upsert(
  :acct, '2026-01-01T00:00:00+02:00', '2026-01-09T00:00:00+02:00',
  '[{"external_id": "wf1-b", "transaction_date": "2026-01-06", "booked_at": "2026-01-06T12:00:00+02:00",
     "amount_minor": -45000, "original_amount_minor": -1000, "original_currency": "USD",
     "description": "EXAMPLE STORE", "payee": "EXAMPLE", "notes": null, "pending": false}]'
) \gset
SELECT pg_temp.expect(:unchanged_src IS NOT NULL, '(k) expected coverage for an unchanged response with a new window');
SELECT pg_temp.expect(count(*) = 1, '(k) expected the unchanged row to keep its sync record')
FROM transaction_actual_sync s JOIN transaction t ON t.id = s.transaction_id
WHERE t.account_id = :acct AND t.external_id = 'wf1-b' AND s.target_id = :target_id;

-- Remove the synthetic rows so that later tests start from the seed state.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM import_source WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
DELETE FROM person WHERE id = :adopt_person;
