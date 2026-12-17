#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF3_WORKFLOW="$SCRIPT_DIR/../../services/apps/n8n/workflows/finance/wf3-actual-sync.json"
WF1_WORKFLOW="$SCRIPT_DIR/../../services/apps/n8n/workflows/finance/wf1-monobank-daily.json"
CONTAINER_NAME="happyhouse-finance-sql-test-$$"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$TMP_DIR"
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name "$CONTAINER_NAME" \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  -e POSTGRES_DB=finance \
  postgres:18-alpine >/dev/null

for _ in $(seq 1 30); do
  if docker exec "$CONTAINER_NAME" psql -h 127.0.0.1 -U postgres -d finance -Atqc 'SELECT 1' >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

run_sql() {
  local file="$1"
  echo "Applying ${file#"$SCRIPT_DIR"/}..."
  # Strip dbmate down-migration section so plain psql applies only -- migrate:up.
  sed '/^-- migrate:down/,$d' "$file" | docker exec -i "$CONTAINER_NAME" psql -U postgres -d finance -v ON_ERROR_STOP=1 >/dev/null
}

for f in "$SCRIPT_DIR"/migrations/*.sql; do
  run_sql "$f"
done

for f in "$SCRIPT_DIR"/seeds/*.sql; do
  run_sql "$f"
done

echo "Running multi-target rollback regression..."
bash "$SCRIPT_DIR/tests/test_multi_actual_targets_rollback.sh" "$CONTAINER_NAME"

for f in "$SCRIPT_DIR"/tests/*.sql; do
  run_sql "$f"
done

psql_query() {
  docker exec -i "$CONTAINER_NAME" psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq "$@"
}

wait_for_marker() {
  local file="$1"
  local marker="$2"
  for _ in $(seq 1 100); do
    if [ -f "$file" ] && grep -qF "$marker" "$file"; then
      return 0
    fi
    sleep 0.05
  done
  echo "ERROR: timed out waiting for marker '$marker' in $file" >&2
  [ -f "$file" ] && cat "$file" >&2
  return 1
}

wait_for_lock_wait() {
  local app_name="$1"
  local pid="$2"
  local label="$3"
  local waiting
  for _ in $(seq 1 100); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "ERROR: $label finished without blocking on the row lock." >&2
      return 1
    fi
    waiting="$(psql_query -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$app_name' AND wait_event_type = 'Lock';")"
    if [ "$waiting" = "1" ]; then
      return 0
    fi
    sleep 0.05
  done
  echo "ERROR: timed out waiting for $label to block on a row lock." >&2
  return 1
}

test_wf3_concurrency() {
  echo "Running WF-3 two-session concurrency checks..."

  local mark_synced_sql
  mark_synced_sql="$(python3 - "$WF3_WORKFLOW" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    workflow = json.load(handle)
for node in workflow["nodes"]:
    if node.get("name") == "Mark Synced":
        print(node["parameters"]["query"].strip().rstrip(";"))
        sys.exit(0)
sys.exit("Mark Synced node not found")
PY
)"

  local setup_out acct_id target_id tx1_id tx1_seen tx2_id tx2_seen
  setup_out="$(psql_query <<'SQL'
WITH acct AS (
  INSERT INTO account (bank_id, external_id, iban, name, currency)
  SELECT id, 'mono-wf3-conc-test', 'UA000000000000000000000000499', 'WF-3 Concurrency Test', 'UAH'
  FROM bank
  WHERE code = 'monobank'
  RETURNING id
),
tgt AS (
  INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
  SELECT id, '00000000-0000-0000-0000-000000000000', 'actual-account-wf3-conc'
  FROM acct
  RETURNING id, account_id
),
tx1 AS (
  INSERT INTO transaction (account_id, external_id, transaction_date, amount_minor, description, pending, updated_at)
  SELECT account_id, 'wf3-conc-1', DATE '2026-01-10', -1000, 'Order 1', false, now() - interval '1 hour'
  FROM tgt
  RETURNING id, updated_at::text AS seen_at
),
tx2 AS (
  INSERT INTO transaction (account_id, external_id, transaction_date, amount_minor, description, pending, updated_at)
  SELECT account_id, 'wf3-conc-2', DATE '2026-01-11', -2000, 'Order 2', false, now() - interval '1 hour'
  FROM tgt
  RETURNING id, updated_at::text AS seen_at
)
SELECT tgt.account_id, tgt.id, tx1.id, tx1.seen_at, tx2.id, tx2.seen_at
FROM tgt, tx1, tx2;
SQL
)"
  IFS='|' read -r acct_id target_id tx1_id tx1_seen tx2_id tx2_seen <<<"$setup_out"

  # Case 1: Session A holds an uncommitted UPDATE while Session B runs Mark Synced.
  # Session B must block, and the row must remain pending after both commit.
  local fifo_a1="$TMP_DIR/sess_a1.in"
  mkfifo "$fifo_a1"
  exec 3<>"$fifo_a1"
  docker exec -i -e PGAPPNAME=wf3_sess_a1 "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq < "$fifo_a1" > "$TMP_DIR/sess_a1.out" 2>&1 &
  local pid_a1=$!

  cat >&3 <<SQL
BEGIN;
UPDATE transaction SET amount_minor = -1500 WHERE id = $tx1_id;
SELECT 'A1_LOCKED';
SQL
  wait_for_marker "$TMP_DIR/sess_a1.out" "A1_LOCKED"

  local ack1_json
  ack1_json="$(printf '[{"id":%s,"target_id":%s,"updated_at":"%s"}]' "$tx1_id" "$target_id" "$tx1_seen")"
  docker exec -i -e PGAPPNAME=wf3_sess_b1 "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq > "$TMP_DIR/sess_b1.out" 2>&1 <<SQL &
PREPARE wf3_mark_synced(jsonb) AS $mark_synced_sql;
EXECUTE wf3_mark_synced('$ack1_json'::jsonb);
SQL
  local pid_b1=$!

  if ! wait_for_lock_wait "wf3_sess_b1" "$pid_b1" "Case 1 Mark Synced"; then
    printf 'ROLLBACK;\n\\q\n' >&3
    exec 3>&-
    wait "$pid_a1" 2>/dev/null || true
    wait "$pid_b1" 2>/dev/null || true
    return 1
  fi

  printf 'COMMIT;\n\\q\n' >&3
  exec 3>&-
  wait "$pid_a1"
  wait "$pid_b1"

  local sync_count1 pending_count1
  sync_count1="$(psql_query -c "SELECT count(*) FROM transaction_actual_sync WHERE transaction_id = $tx1_id AND target_id = $target_id;")"
  pending_count1="$(psql_query -c "SELECT count(*) FROM v_actual_pending WHERE id = $tx1_id AND target_id = $target_id;")"
  if [ "$sync_count1" != "0" ] || [ "$pending_count1" != "1" ]; then
    echo "ERROR: Case 1 failed: expected sync_count=0 pending_count=1, got sync_count=$sync_count1 pending_count=$pending_count1" >&2
    return 1
  fi

  # Case 2: Session A holds an uncommitted Mark Synced while Session B runs a material UPDATE.
  # Session B must block, and the trigger must clear the sync marker after both commit.
  local fifo_a2="$TMP_DIR/sess_a2.in"
  mkfifo "$fifo_a2"
  exec 4<>"$fifo_a2"
  docker exec -i -e PGAPPNAME=wf3_sess_a2 "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq < "$fifo_a2" > "$TMP_DIR/sess_a2.out" 2>&1 &
  local pid_a2=$!

  local ack2_json
  ack2_json="$(printf '[{"id":%s,"target_id":%s,"updated_at":"%s"}]' "$tx2_id" "$target_id" "$tx2_seen")"
  cat >&4 <<SQL
BEGIN;
PREPARE wf3_mark_synced(jsonb) AS $mark_synced_sql;
EXECUTE wf3_mark_synced('$ack2_json'::jsonb);
SELECT 'A2_LOCKED';
SQL
  wait_for_marker "$TMP_DIR/sess_a2.out" "A2_LOCKED"

  docker exec -i -e PGAPPNAME=wf3_sess_b2 "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq > "$TMP_DIR/sess_b2.out" 2>&1 <<SQL &
UPDATE transaction SET notes = 'Concurrent material update' WHERE id = $tx2_id;
SQL
  local pid_b2=$!

  if ! wait_for_lock_wait "wf3_sess_b2" "$pid_b2" "Case 2 material UPDATE"; then
    printf 'ROLLBACK;\n\\q\n' >&4
    exec 4>&-
    wait "$pid_a2" 2>/dev/null || true
    wait "$pid_b2" 2>/dev/null || true
    return 1
  fi

  printf 'COMMIT;\n\\q\n' >&4
  exec 4>&-
  wait "$pid_a2"
  wait "$pid_b2"

  local sync_count2 pending_count2
  sync_count2="$(psql_query -c "SELECT count(*) FROM transaction_actual_sync WHERE transaction_id = $tx2_id AND target_id = $target_id;")"
  pending_count2="$(psql_query -c "SELECT count(*) FROM v_actual_pending WHERE id = $tx2_id AND target_id = $target_id;")"
  if [ "$sync_count2" != "0" ] || [ "$pending_count2" != "1" ]; then
    echo "ERROR: Case 2 failed: expected sync_count=0 pending_count=1, got sync_count=$sync_count2 pending_count=$pending_count2" >&2
    return 1
  fi

  psql_query <<SQL >/dev/null
DELETE FROM transaction WHERE account_id = $acct_id;
DELETE FROM account WHERE id = $acct_id;
SQL
}

extract_node_query() {
  python3 - "$1" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    workflow = json.load(handle)
for node in workflow["nodes"]:
    if node.get("name") == sys.argv[2]:
        print(node["parameters"]["query"].strip().rstrip(";"))
        sys.exit(0)
sys.exit(f"{sys.argv[2]} node not found")
PY
}

test_wf1_wf3_lock_order() {
  echo "Running WF-1 and WF-3 lock order check..."

  local mark_synced_sql wf1_upsert_sql
  mark_synced_sql="$(extract_node_query "$WF3_WORKFLOW" "Mark Synced")"
  wf1_upsert_sql="$(extract_node_query "$WF1_WORKFLOW" "Atomic Upsert")"

  local setup_out acct_id target_id tx1_id tx1_seen tx2_id tx2_seen
  setup_out="$(psql_query <<'SQL'
WITH acct AS (
  INSERT INTO account (bank_id, external_id, iban, name, currency)
  SELECT id, 'mono-lock-order-test', 'UA000000000000000000000000498', 'Lock Order Test', 'UAH'
  FROM bank
  WHERE code = 'monobank'
  RETURNING id
),
tgt AS (
  INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
  SELECT id, '00000000-0000-0000-0000-000000000000', 'actual-account-lock-order'
  FROM acct
  RETURNING id, account_id
),
tx1 AS (
  INSERT INTO transaction (account_id, external_id, transaction_date, booked_at, amount_minor, description, pending, updated_at)
  SELECT account_id, 'lock-order-1', DATE '2026-01-10', TIMESTAMPTZ '2026-01-10T10:00:00Z', -1000, 'Order 1', false, now() - interval '1 hour'
  FROM tgt
  RETURNING id, updated_at::text AS seen_at
),
tx2 AS (
  INSERT INTO transaction (account_id, external_id, transaction_date, booked_at, amount_minor, description, pending, updated_at)
  SELECT account_id, 'lock-order-2', DATE '2026-01-11', TIMESTAMPTZ '2026-01-11T10:00:00Z', -2000, 'Order 2', false, now() - interval '1 hour'
  FROM tgt
  RETURNING id, updated_at::text AS seen_at
)
SELECT tgt.account_id, tgt.id, tx1.id, tx1.seen_at, tx2.id, tx2.seen_at
FROM tgt, tx1, tx2;
SQL
)"
  IFS='|' read -r acct_id target_id tx1_id tx1_seen tx2_id tx2_seen <<<"$setup_out"

  local ack_json rows_json
  ack_json="$(printf '[{"id":%s,"target_id":%s,"updated_at":"%s"},{"id":%s,"target_id":%s,"updated_at":"%s"}]' \
    "$tx1_id" "$target_id" "$tx1_seen" "$tx2_id" "$target_id" "$tx2_seen")"
  rows_json='[{"external_id":"lock-order-2","transaction_date":"2026-01-11","booked_at":"2026-01-11T10:00:00Z","amount_minor":-2500,"description":"Order 2 changed","payee":null,"notes":null,"pending":false},{"external_id":"lock-order-1","transaction_date":"2026-01-10","booked_at":"2026-01-10T10:00:00Z","amount_minor":-1500,"description":"Order 1 changed","payee":null,"notes":null,"pending":false}]'

  # The WF-3 session locks row 1, the WF-1 writer starts and must wait on row 1,
  # then the WF-3 session locks row 2 and commits. With one lock order there is no deadlock.
  local fifo_a="$TMP_DIR/sess_lo_a.in"
  mkfifo "$fifo_a"
  exec 5<>"$fifo_a"
  docker exec -i -e PGAPPNAME=lo_sess_a "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq < "$fifo_a" > "$TMP_DIR/sess_lo_a.out" 2>&1 &
  local pid_a=$!

  cat >&5 <<SQL
BEGIN;
SELECT id FROM transaction WHERE id = $tx1_id FOR SHARE;
SELECT 'LO_A_LOCKED';
SQL
  wait_for_marker "$TMP_DIR/sess_lo_a.out" "LO_A_LOCKED"

  docker exec -i -e PGAPPNAME=lo_sess_b "$CONTAINER_NAME" \
    psql -U postgres -d finance -v ON_ERROR_STOP=1 -Atq > "$TMP_DIR/sess_lo_b.out" 2>&1 <<SQL &
PREPARE wf1_upsert(int, timestamptz, timestamptz, jsonb) AS $wf1_upsert_sql;
EXECUTE wf1_upsert($acct_id, '2026-01-01T00:00:00Z', '2026-01-20T00:00:00Z', '$rows_json'::jsonb);
SQL
  local pid_b=$!

  if ! wait_for_lock_wait "lo_sess_b" "$pid_b" "WF-1 writer"; then
    printf 'ROLLBACK;\n\\q\n' >&5
    exec 5>&-
    wait "$pid_a" 2>/dev/null || true
    wait "$pid_b" 2>/dev/null || true
    return 1
  fi

  cat >&5 <<SQL
PREPARE wf3_mark_synced(jsonb) AS $mark_synced_sql;
EXECUTE wf3_mark_synced('$ack_json'::jsonb);
SELECT 'LO_A_MARKED';
COMMIT;
\\q
SQL
  exec 5>&-
  if ! wait "$pid_a"; then
    echo "ERROR: lock order check failed in the WF-3 session:" >&2
    cat "$TMP_DIR/sess_lo_a.out" >&2
    return 1
  fi
  if ! wait "$pid_b"; then
    echo "ERROR: lock order check failed in the WF-1 session:" >&2
    cat "$TMP_DIR/sess_lo_b.out" >&2
    return 1
  fi
  if grep -qi "deadlock" "$TMP_DIR/sess_lo_a.out" "$TMP_DIR/sess_lo_b.out"; then
    echo "ERROR: deadlock detected between WF-1 and WF-3 sessions" >&2
    return 1
  fi

  local state
  state="$(psql_query -c "SELECT (SELECT count(*) FROM transaction_actual_sync WHERE transaction_id IN ($tx1_id, $tx2_id)) || '/' || (SELECT count(*) FROM v_actual_pending WHERE id IN ($tx1_id, $tx2_id) AND target_id = $target_id) || '/' || (SELECT string_agg(amount_minor::text, ',' ORDER BY id) FROM transaction WHERE id IN ($tx1_id, $tx2_id));")"
  if [ "$state" != "0/2/-1500,-2500" ]; then
    echo "ERROR: lock order check failed: expected sync/pending/amounts 0/2/-1500,-2500, got $state" >&2
    return 1
  fi

  psql_query <<SQL >/dev/null
DELETE FROM transaction WHERE account_id = $acct_id;
DELETE FROM import_source WHERE account_id = $acct_id;
DELETE FROM account WHERE id = $acct_id;
SQL
}

run_wf1_window_tests() {
  if ! command -v node >/dev/null 2>&1; then
    echo "SKIP: node is not installed. WF-1 window tests did not run." >&2
    return 0
  fi
  echo "Running WF-1 window tests..."
  node --test "$SCRIPT_DIR/tests/test_wf1_windows.mjs"
}

test_wf3_concurrency
test_wf1_wf3_lock_order
run_wf1_window_tests

echo "All finance SQL migrations, seeds, and tests passed."
