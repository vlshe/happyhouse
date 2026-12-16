#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTAINER_NAME="${1:?missing test container name}"

docker exec "$CONTAINER_NAME" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
  -c 'CREATE DATABASE finance_rollback' >/dev/null

{
  sed '/^-- migrate:down/,$d' "$SCRIPT_DIR/migrations/202612130001_initial_schema.sql"
  sed '/^-- migrate:down/,$d' "$SCRIPT_DIR/migrations/202612150001_multi_actual_targets.sql"
  cat <<'SQL'
CREATE FUNCTION pg_temp.expect(cond boolean, msg text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF cond IS NOT TRUE THEN
    RAISE EXCEPTION 'test_multi_actual_targets_rollback: %', msg;
  END IF;
END;
$$;

INSERT INTO bank (code, name)
VALUES ('rollback-test', 'Rollback test')
RETURNING id AS bank_id \gset

INSERT INTO account (bank_id, external_id, name, currency)
VALUES (:bank_id, 'rollback-mapped', 'Mapped test account', 'USD')
RETURNING id AS mapped_account \gset

INSERT INTO account (bank_id, external_id, name, currency)
VALUES (:bank_id, 'rollback-unmapped', 'Unmapped test account', 'USD')
RETURNING id AS unmapped_account \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:mapped_account, 'selected-budget', 'selected-account')
RETURNING id AS selected_target \gset

INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:mapped_account, 'other-budget', 'other-account')
RETURNING id AS other_target \gset

SELECT pg_temp.expect(:selected_target < :other_target, 'the selected target must have the lowest ID');

INSERT INTO transaction (account_id, external_id, transaction_date, amount_minor, description)
VALUES
  (:mapped_account, 'other-only', DATE '2026-01-01', -100, 'Only the other target is synced'),
  (:mapped_account, 'both-synced', DATE '2026-01-02', -200, 'Both targets are synced'),
  (:mapped_account, 'selected-only', DATE '2026-01-03', -300, 'Only the selected target is synced'),
  (:mapped_account, 'neither-synced', DATE '2026-01-04', -400, 'Neither target is synced'),
  (:unmapped_account, 'no-target', DATE '2026-01-05', -500, 'No targets are configured'),
  (:unmapped_account, 'unrelated-sync', DATE '2026-01-06', -600, 'An unrelated target is synced');

INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT id, :selected_target, TIMESTAMPTZ '2026-01-10 00:00:00+00'
FROM transaction
WHERE account_id = :mapped_account AND external_id IN ('both-synced', 'selected-only');

INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT id, :other_target, TIMESTAMPTZ '2026-02-10 00:00:00+00'
FROM transaction
WHERE (account_id = :mapped_account AND external_id IN ('other-only', 'both-synced'))
   OR (account_id = :unmapped_account AND external_id = 'unrelated-sync');

SELECT pg_temp.expect(count(*) = 1 AND bool_and(v.target_id = :selected_target),
                      'the selected target must be pending before rollback')
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id
WHERE t.account_id = :mapped_account AND t.external_id = 'other-only';
SQL
  sed -n '/^-- migrate:down/,$p' "$SCRIPT_DIR/migrations/202612150001_multi_actual_targets.sql"
  cat <<'SQL'
SELECT pg_temp.expect(count(*) = 1 AND bool_and(actual_budget_id = 'selected-budget'
                                                AND actual_account_id = 'selected-account'),
                      'rollback must retain the lowest-ID target')
FROM account WHERE id = :mapped_account;

SELECT pg_temp.expect(count(*) = 1 AND bool_and(actual_synced_at IS NULL),
                      'a sync marker for another target must not mark the selected target synced')
FROM transaction WHERE account_id = :mapped_account AND external_id = 'other-only';

SELECT pg_temp.expect(count(*) = 1, 'the selected target transaction must remain pending')
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id
WHERE t.account_id = :mapped_account AND t.external_id = 'other-only';

SELECT pg_temp.expect(count(*) = 2 AND bool_and(actual_synced_at = TIMESTAMPTZ '2026-01-10 00:00:00+00'),
                      'rollback must retain the selected target sync timestamp')
FROM transaction
WHERE account_id = :mapped_account AND external_id IN ('both-synced', 'selected-only');

SELECT pg_temp.expect(count(*) = 0, 'transactions synced to the selected target must not be pending')
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id
WHERE t.account_id = :mapped_account AND t.external_id IN ('both-synced', 'selected-only');

SELECT pg_temp.expect(count(*) = 1 AND bool_and(actual_synced_at IS NULL),
                      'a transaction with no sync markers must remain pending')
FROM transaction WHERE account_id = :mapped_account AND external_id = 'neither-synced';

SELECT pg_temp.expect(count(*) = 1, 'a transaction with no sync markers must appear in the pending view')
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id
WHERE t.account_id = :mapped_account AND t.external_id = 'neither-synced';

SELECT pg_temp.expect(count(*) = 1 AND bool_and(actual_budget_id IS NULL AND actual_account_id IS NULL),
                      'an account without targets must retain NULL target fields')
FROM account WHERE id = :unmapped_account;

SELECT pg_temp.expect(count(*) = 2 AND bool_and(actual_synced_at IS NULL),
                      'an account without targets must retain NULL sync markers')
FROM transaction WHERE account_id = :unmapped_account;

SELECT pg_temp.expect(count(*) = 0, 'an account without targets must not appear in the pending view')
FROM v_actual_pending v
JOIN transaction t ON t.id = v.id
WHERE t.account_id = :unmapped_account;
SQL
} | docker exec -i "$CONTAINER_NAME" psql -U postgres -d finance_rollback -v ON_ERROR_STOP=1 >/dev/null
