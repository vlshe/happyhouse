-- WF-3 (push to Actual Budget): test the pending select and the guarded mark-synced update.
--
-- pg_temp.wf3_select holds the exact select statement of the n8n Postgres node.
-- pg_temp.wf3_mark_synced holds the exact update statement. Its n8n query parameter is:
--   $1  JSON array of {"id": <transaction.id>, "updated_at": <text from wf3_select>} (jsonb)
--
-- The update marks a row synced only when updated_at did not change after the select.
-- A row that changes between the select and the update stays in v_actual_pending.
-- The test uses a synthetic account and deletes its rows at the end.

CREATE FUNCTION pg_temp.expect(cond boolean, msg text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF cond IS NOT TRUE THEN
    RAISE EXCEPTION 'test_wf3_actual_sync: %', msg;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.wf3_select()
RETURNS TABLE (
  id bigint, actual_budget_id text, account text, date text, amount integer,
  imported_id text, payee_name text, imported_payee text, notes text,
  cleared boolean, updated_at text
)
LANGUAGE sql
AS $sql$
SELECT
  v.id,
  v.actual_budget_id,
  v.account,
  v.date::text,
  v.amount::integer,
  v.imported_id,
  v.payee_name,
  v.imported_payee,
  v.notes,
  v.cleared,
  t.updated_at::text AS updated_at
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id;
$sql$;

CREATE FUNCTION pg_temp.wf3_mark_synced(jsonb)
RETURNS void
LANGUAGE sql
AS $sql$
UPDATE transaction t
SET actual_synced_at = now()
FROM jsonb_to_recordset($1::jsonb) AS r(id bigint, updated_at text)
WHERE t.id = r.id
  AND t.updated_at = r.updated_at::timestamptz
  AND t.actual_synced_at IS NULL;
$sql$;

-- Synthetic account for this test.
INSERT INTO account (bank_id, external_id, iban, name, currency, actual_budget_id, actual_account_id)
SELECT id, 'mono-wf3-test', 'UA000000000000000000000000401', 'WF-3 Test Mono', 'UAH',
       '00000000-0000-0000-0000-000000000000', 'actual-account-wf3-test'
FROM bank
WHERE code = 'monobank'
RETURNING id AS acct \gset

-- The rows have an old updated_at. INSERT does not fire trg_tx_mark_dirty, so the value stays.
INSERT INTO transaction (account_id, external_id, transaction_date, amount_minor, description, payee, pending, updated_at)
VALUES
  (:acct, 'wf3-clean', DATE '2026-01-05', -12000, 'Coffee', NULL, false, now() - interval '1 hour'),
  (:acct, 'wf3-raced', DATE '2026-01-06', -3000, 'Metro', NULL, true, now() - interval '1 hour');

SELECT max(id) FILTER (WHERE imported_payee = 'Coffee') AS clean_id,
       max(id) FILTER (WHERE imported_payee = 'Metro') AS raced_id,
       count(*) AS selected,
       bool_and(amount::bigint = (SELECT amount_minor FROM transaction t WHERE t.id = s.id)) AS amounts_ok,
       max(payee_name) FILTER (WHERE imported_payee = 'Coffee') AS clean_payee,
       bool_or(cleared) FILTER (WHERE imported_payee = 'Metro') AS raced_cleared,
       jsonb_agg(jsonb_build_object('id', id, 'updated_at', updated_at))::text AS payload
FROM pg_temp.wf3_select() s
WHERE account = 'actual-account-wf3-test' \gset

SELECT pg_temp.expect(:selected = 2, format('expected 2 selected rows, got %s', :selected));
SELECT pg_temp.expect(:'amounts_ok'::boolean, 'expected amount to equal amount_minor');
SELECT pg_temp.expect(:'clean_payee' = 'Coffee', 'expected payee_name to fall back to description');
SELECT pg_temp.expect(NOT :'raced_cleared'::boolean, 'expected a pending row to have cleared = false');

-- (b) A bank import changes the raced row after the select. The trigger sets a new updated_at.
UPDATE transaction SET pending = false, amount_minor = -2900 WHERE id = :raced_id;

SELECT pg_temp.wf3_mark_synced(:'payload'::jsonb);

-- (a) The clean row is synced and leaves v_actual_pending.
SELECT pg_temp.expect(actual_synced_at IS NOT NULL, '(a) expected the clean row to be marked synced')
FROM transaction WHERE id = :clean_id;
SELECT pg_temp.expect(count(*) = 0, '(a) expected the clean row to leave v_actual_pending')
FROM v_actual_pending WHERE id = :clean_id;

-- (b) The raced row is not synced and stays in v_actual_pending with the new values.
SELECT pg_temp.expect(actual_synced_at IS NULL, '(b) expected the raced row to stay unsynced')
FROM transaction WHERE id = :raced_id;
SELECT pg_temp.expect(count(*) = 1 AND bool_and(amount = -2900) AND bool_and(cleared),
                      '(b) expected the raced row in v_actual_pending with the new values')
FROM v_actual_pending WHERE id = :raced_id;

-- The next run selects the raced row again and marks it synced.
SELECT jsonb_agg(jsonb_build_object('id', id, 'updated_at', updated_at))::text AS payload2
FROM pg_temp.wf3_select()
WHERE account = 'actual-account-wf3-test' \gset

SELECT pg_temp.wf3_mark_synced(:'payload2'::jsonb);

SELECT pg_temp.expect(count(*) = 0, 'expected no pending rows after the second run')
FROM v_actual_pending WHERE account = 'actual-account-wf3-test';

-- A second update with the same payload changes nothing (actual_synced_at IS NULL guard).
SELECT actual_synced_at::text AS synced_before FROM transaction WHERE id = :raced_id \gset
SELECT pg_temp.wf3_mark_synced(:'payload2'::jsonb);
SELECT pg_temp.expect(actual_synced_at::text = :'synced_before', 'expected a repeated update to change nothing')
FROM transaction WHERE id = :raced_id;

-- Remove the synthetic rows so that later tests start from the seed state.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
