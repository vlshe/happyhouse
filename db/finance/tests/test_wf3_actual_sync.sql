-- WF-3 (push to Actual Budget): test the pending select, the guarded mark-synced insert,
-- and 1-to-many per-target sync tracking.
--
-- pg_temp.wf3_select holds the exact select statement of the n8n Postgres node.
-- pg_temp.wf3_mark_synced holds the exact insert statement. Its n8n query parameter is:
--   $1  JSON array of {"id": <transaction.id>, "target_id": <target_id>, "updated_at": <text>} (jsonb)
--
-- The insert marks a (transaction, target) pair synced only when updated_at did not change
-- after the select. A row that changes between the select and the insert stays in v_actual_pending.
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
  id bigint, target_id int, actual_budget_id text, account text, date text, amount integer,
  imported_id text, payee_name text, imported_payee text, notes text,
  cleared boolean, updated_at text
)
LANGUAGE sql
AS $sql$
SELECT
  v.id,
  v.target_id,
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
JOIN transaction t ON t.id = v.id
ORDER BY v.actual_budget_id, v.account, v.date, v.id, v.target_id;
$sql$;

CREATE FUNCTION pg_temp.wf3_mark_synced(jsonb)
RETURNS void
LANGUAGE sql
AS $sql$
WITH acked AS (
  SELECT r.id, r.target_id, r.updated_at::timestamptz AS seen_at
  FROM jsonb_to_recordset($1::jsonb) AS r(id bigint, target_id int, updated_at text)
),
locked AS (
  SELECT t.id, a.target_id
  FROM transaction t
  JOIN acked a ON a.id = t.id
  JOIN account_actual_target tgt ON tgt.id = a.target_id AND tgt.account_id = t.account_id
  WHERE t.updated_at = a.seen_at
  ORDER BY t.id
  FOR SHARE OF t
)
INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT id, target_id, now() FROM locked
ON CONFLICT (transaction_id, target_id) DO NOTHING;
$sql$;

-- Synthetic account mapped to two Actual Budget targets (1-to-many).
INSERT INTO account (bank_id, external_id, iban, name, currency)
SELECT id, 'mono-wf3-test', 'UA000000000000000000000000401', 'WF-3 Test Mono', 'UAH'
FROM bank
WHERE code = 'monobank'
RETURNING id AS acct \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf3-test-a')
RETURNING id AS target_a \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf3-test-b')
RETURNING id AS target_b \gset

-- The rows have an old updated_at. INSERT does not fire trg_tx_mark_dirty, so the value stays.
INSERT INTO transaction (account_id, external_id, transaction_date, amount_minor, description, payee, pending, updated_at)
VALUES
  (:acct, 'wf3-clean', DATE '2026-01-05', -12000, 'Coffee', NULL, false, now() - interval '1 hour'),
  (:acct, 'wf3-raced', DATE '2026-01-06', -3000, 'Metro', NULL, true, now() - interval '1 hour');

-- Both targets appear in v_actual_pending (2 transactions x 2 targets = 4 rows).
SELECT count(*) AS total_pending
FROM pg_temp.wf3_select()
WHERE target_id IN (:target_a, :target_b) \gset
SELECT pg_temp.expect(:total_pending = 4, format('expected 4 pending rows across 2 targets, got %s', :total_pending));

-- Select target A batch.
SELECT max(id) FILTER (WHERE imported_payee = 'Coffee') AS clean_id,
       max(id) FILTER (WHERE imported_payee = 'Metro') AS raced_id,
       count(*) AS selected_a,
       bool_and(amount::bigint = (SELECT amount_minor FROM transaction t WHERE t.id = s.id)) AS amounts_ok,
       max(payee_name) FILTER (WHERE imported_payee = 'Coffee') AS clean_payee,
       bool_or(cleared) FILTER (WHERE imported_payee = 'Metro') AS raced_cleared,
       jsonb_agg(jsonb_build_object('id', id, 'target_id', target_id, 'updated_at', updated_at))::text AS payload_a
FROM pg_temp.wf3_select() s
WHERE target_id = :target_a \gset

SELECT pg_temp.expect(:selected_a = 2, format('expected 2 selected rows for target A, got %s', :selected_a));
SELECT pg_temp.expect(:'amounts_ok'::boolean, 'expected amount to equal amount_minor');
SELECT pg_temp.expect(:'clean_payee' = 'Coffee', 'expected payee_name to fall back to description');
SELECT pg_temp.expect(NOT :'raced_cleared'::boolean, 'expected a pending row to have cleared = false');

-- (b) A bank import changes the raced row after the select. The trigger sets a new updated_at.
UPDATE transaction SET pending = false, amount_minor = -2900 WHERE id = :raced_id;

-- Acknowledge target A only (simulates target B failing or running in a separate batch).
SELECT pg_temp.wf3_mark_synced(:'payload_a'::jsonb);

-- (a) The clean row is synced for target A, and stays pending for target B.
SELECT pg_temp.expect(count(*) = 1, '(a) expected clean row synced for target A')
FROM transaction_actual_sync WHERE transaction_id = :clean_id AND target_id = :target_a;
SELECT pg_temp.expect(count(*) = 0, '(a) expected clean row to leave v_actual_pending for target A')
FROM v_actual_pending WHERE id = :clean_id AND target_id = :target_a;
SELECT pg_temp.expect(count(*) = 1, '(a) expected clean row to remain pending for target B')
FROM v_actual_pending WHERE id = :clean_id AND target_id = :target_b;

-- (b) The raced row is not synced for target A and stays in v_actual_pending with the new values.
SELECT pg_temp.expect(count(*) = 0, '(b) expected raced row to stay unsynced for target A')
FROM transaction_actual_sync WHERE transaction_id = :raced_id AND target_id = :target_a;
SELECT pg_temp.expect(count(*) = 1 AND bool_and(amount = -2900) AND bool_and(cleared),
                      '(b) expected raced row in v_actual_pending for target A with new values')
FROM v_actual_pending WHERE id = :raced_id AND target_id = :target_a;

-- Next run selects the remaining 3 pending rows (raced for target A, clean+raced for target B) and marks them synced.
SELECT jsonb_agg(jsonb_build_object('id', id, 'target_id', target_id, 'updated_at', updated_at))::text AS payload2
FROM pg_temp.wf3_select()
WHERE target_id IN (:target_a, :target_b) \gset

SELECT pg_temp.wf3_mark_synced(:'payload2'::jsonb);

SELECT pg_temp.expect(count(*) = 0, 'expected no pending rows after the second run')
FROM v_actual_pending WHERE target_id IN (:target_a, :target_b);

-- A second insert with the same payload changes nothing (ON CONFLICT DO NOTHING guard).
SELECT synced_at::text AS synced_before
FROM transaction_actual_sync
WHERE transaction_id = :raced_id AND target_id = :target_a \gset
SELECT pg_temp.wf3_mark_synced(:'payload2'::jsonb);
SELECT pg_temp.expect(synced_at::text = :'synced_before', 'expected a repeated mark_synced to change nothing')
FROM transaction_actual_sync
WHERE transaction_id = :raced_id AND target_id = :target_a;

-- (c) A material update re-queues the transaction for all targets.
UPDATE transaction SET notes = 'Updated note' WHERE id = :clean_id;
SELECT pg_temp.expect(count(*) = 2, '(c) expected updated row back in v_actual_pending for both targets')
FROM v_actual_pending WHERE id = :clean_id AND target_id IN (:target_a, :target_b);

-- Mark clean_id synced again for both targets.
SELECT jsonb_agg(jsonb_build_object('id', id, 'target_id', target_id, 'updated_at', updated_at))::text AS payload3
FROM pg_temp.wf3_select()
WHERE id = :clean_id \gset
SELECT pg_temp.wf3_mark_synced(:'payload3'::jsonb);

-- (d) Adding a third target queues existing transactions only for the new target.
INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:acct, '00000000-0000-0000-0000-000000000000', 'actual-account-wf3-test-c')
RETURNING id AS target_c \gset

SELECT pg_temp.expect(count(*) = 2, '(d) expected 2 pending rows for the new target C only')
FROM v_actual_pending WHERE target_id IN (:target_a, :target_b, :target_c);
SELECT pg_temp.expect(bool_and(target_id = :target_c), '(d) expected all pending rows to belong to target C')
FROM v_actual_pending WHERE target_id IN (:target_a, :target_b, :target_c);

-- Remove the synthetic rows so that later tests start from the seed state.
DELETE FROM transaction WHERE account_id = :acct;
DELETE FROM account WHERE id = :acct;
