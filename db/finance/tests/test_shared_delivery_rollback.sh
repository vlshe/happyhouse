#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTAINER_NAME="${1:?missing test container name}"

sql() {
  docker exec -i "$CONTAINER_NAME" psql -U postgres -d finance_delivery_rollback -v ON_ERROR_STOP=1 -q "$@"
}

docker exec "$CONTAINER_NAME" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
  -c 'CREATE DATABASE finance_delivery_rollback' >/dev/null

{
  sed '/^-- migrate:down/,$d' "$SCRIPT_DIR/migrations/202612130001_initial_schema.sql"
  sed '/^-- migrate:down/,$d' "$SCRIPT_DIR/migrations/202612150001_multi_actual_targets.sql"
  cat <<'SQL'
INSERT INTO bank (code, name) VALUES ('rollback', 'Rollback');
INSERT INTO account (bank_id, name, currency) VALUES (1, 'Test', 'USD');
INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (1, 'budget', 'actual');
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (1, '2026-01-01', -100, 'Test');
INSERT INTO transaction_actual_sync (transaction_id, target_id) VALUES (1, 1);
SQL
  sed '/^-- migrate:down/,$d' "$SCRIPT_DIR/migrations/202612170001_shared_delivery.sql"
  cat <<'SQL'
DO $$ BEGIN
  IF (SELECT count(*) FROM transaction_actual_sync WHERE transaction_id = 1 AND target_id = 1) <> 1
     OR EXISTS (SELECT 1 FROM v_actual_pending WHERE id = 1 AND target_id = 1) THEN
    RAISE EXCEPTION 'Actual progress changed during migration';
  END IF;
END $$;
INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id)
VALUES (1, 'firefly', 'instance', 'account');
SQL
} | sql >/dev/null

if output="$(sed -n '/^-- migrate:down/,$p' "$SCRIPT_DIR/migrations/202612170001_shared_delivery.sql" | sql -1 2>&1)"; then
  printf '%s\n' 'ERROR: rollback accepted a Firefly target' >&2
  exit 1
fi
if [[ "$output" != *'rollback would discard delivery data'* ]]; then
  printf '%s\n' 'ERROR: rollback failed for an unexpected reason' "$output" >&2
  exit 1
fi

sql -c "DELETE FROM account_actual_target WHERE provider = 'firefly'" >/dev/null
sql -c "INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id) VALUES (1, 'other-app', 'instance', 'account')" >/dev/null
sql -c "SELECT delivery_review_record(1, (SELECT id FROM account_delivery_target WHERE provider = 'other-app'), NULL, 'rollback_test')" >/dev/null
if output="$(sed -n '/^-- migrate:down/,$p' "$SCRIPT_DIR/migrations/202612170001_shared_delivery.sql" | sql -1 2>&1)"; then
  printf '%s\n' 'ERROR: rollback accepted a review row' >&2
  exit 1
fi
if [[ "$output" != *'rollback would discard delivery data'* ]]; then
  printf '%s\n' 'ERROR: review rollback failed for an unexpected reason' "$output" >&2
  exit 1
fi
sql -c "ALTER TABLE transaction_actual_sync DISABLE TRIGGER delivery_guard_sync; DELETE FROM transaction_actual_sync WHERE provider <> 'actual'; ALTER TABLE transaction_actual_sync ENABLE TRIGGER delivery_guard_sync; DELETE FROM account_actual_target WHERE provider <> 'actual'" >/dev/null
sed -n '/^-- migrate:down/,$p' "$SCRIPT_DIR/migrations/202612170001_shared_delivery.sql" | sql -1 >/dev/null
sql <<'SQL' >/dev/null
DO $$ BEGIN
  IF (SELECT count(*) FROM transaction_actual_sync WHERE transaction_id = 1 AND target_id = 1) <> 1
     OR EXISTS (SELECT 1 FROM v_actual_pending WHERE id = 1 AND target_id = 1) THEN
    RAISE EXCEPTION 'Actual progress changed during rollback';
  END IF;
END $$;
SQL
