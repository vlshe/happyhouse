#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTAINER_NAME="happyhouse-finance-sql-test-$$"

cleanup() {
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name "$CONTAINER_NAME" \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  -e POSTGRES_DB=finance \
  postgres:18-alpine >/dev/null

for _ in $(seq 1 30); do
  if docker exec "$CONTAINER_NAME" pg_isready -U postgres -d finance >/dev/null 2>&1; then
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

for f in "$SCRIPT_DIR"/tests/*.sql; do
  run_sql "$f"
done

echo "All finance SQL migrations, seeds, and tests passed."
