#!/usr/bin/env bash
# Applies the finance database migrations in db/finance/migrations/ with dbmate.
# Run it after deploy-apps.sh, when Secret finance-db-secret exists in namespace n8n.
#
# The script writes the migration files to ConfigMap finance-db-migrations.
# It then runs the one-shot Job finance-db-migrate in namespace n8n.
# The Job reads username, password, host, port, and database from Secret finance-db-secret.
# dbmate records the applied versions in table schema_migrations, so a second run changes nothing.
#
# This script changes the cluster. Set DRY_RUN=1 or use --dry-run to print the manifests.
# The dry run does not connect to the cluster.
#
# Optional: KUBE_CONTEXT, MIGRATE_TIMEOUT (seconds to wait for the Job, default 300).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

DBMATE_IMAGE="ghcr.io/amacneil/dbmate:2.39.0"
NAMESPACE="n8n"
CONFIGMAP="finance-db-migrations"
JOB="finance-db-migrate"
DB_SECRET="finance-db-secret"
MIGRATIONS_DIR="db/finance/migrations"
MIGRATE_TIMEOUT="${MIGRATE_TIMEOUT:-300}"

usage() {
  echo "Usage: $(basename "$0") [--dry-run]"
  echo "Applies ${MIGRATIONS_DIR}/*.sql to the finance database with a dbmate Job."
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: ${arg}" >&2
      usage >&2
      exit 2
      ;;
  esac
done

shopt -s nullglob
MIGRATION_FILES=("$MIGRATIONS_DIR"/*.sql)
shopt -u nullglob
if [ "${#MIGRATION_FILES[@]}" -eq 0 ]; then
  echo "ERROR: no migration files in ${MIGRATIONS_DIR}" >&2
  exit 1
fi

MIGRATIONS_SHA256="$(sha256sum "${MIGRATION_FILES[@]}" | sha256sum | cut -c1-64)"

# render_configmap: print the ConfigMap with one key for each migration file.
# kubectl renders it locally (--dry-run=client) and does not connect to the cluster.
render_configmap() {
  local from_file=() f
  for f in "${MIGRATION_FILES[@]}"; do
    from_file+=(--from-file="$f")
  done
  kubectl create configmap "$CONFIGMAP" -n "$NAMESPACE" "${from_file[@]}" \
    --dry-run=client -o yaml
}

# render_job: print the one-shot dbmate Job.
# The password goes to PGPASSWORD, so special characters do not break DATABASE_URL.
render_job() {
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/name: ${JOB}
    app.kubernetes.io/part-of: happyhouse
spec:
  backoffLimit: 0
  activeDeadlineSeconds: ${MIGRATE_TIMEOUT}
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ${JOB}
        app.kubernetes.io/part-of: happyhouse
      annotations:
        happyhouse/migrations-sha256: "${MIGRATIONS_SHA256}"
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: dbmate
          image: ${DBMATE_IMAGE}
          args:
            - --wait
            - --wait-timeout=60s
            - --no-dump-schema
            - --migrations-dir=/db/migrations
            - migrate
          env:
            - name: DB_USER
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: username
            - name: PGPASSWORD
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: password
            - name: DB_HOST
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: host
            - name: DB_PORT
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: port
            - name: DB_NAME
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: database
            - name: DATABASE_URL
              value: "postgres://\$(DB_USER)@\$(DB_HOST):\$(DB_PORT)/\$(DB_NAME)?sslmode=disable"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: migrations
              mountPath: /db/migrations
              readOnly: true
      volumes:
        - name: migrations
          configMap:
            name: ${CONFIGMAP}
EOF
}

if is_dry_run; then
  echo "# dry run: manifests for ${NAMESPACE}/${CONFIGMAP} and ${NAMESPACE}/${JOB} (no cluster change)"
  render_configmap
  echo "---"
  render_job
  exit 0
fi

load_env

echo "== Step 1: Check Secret ${NAMESPACE}/${DB_SECRET} =="
if ! kube get secret "$DB_SECRET" -n "$NAMESPACE" >/dev/null; then
  echo "ERROR: Secret ${NAMESPACE}/${DB_SECRET} not found (run deploy-apps.sh first)" >&2
  exit 1
fi

echo "== Step 2: Apply ConfigMap ${NAMESPACE}/${CONFIGMAP} (${#MIGRATION_FILES[@]} files) =="
render_configmap | kube apply -f -

echo "== Step 3: Run Job ${NAMESPACE}/${JOB} =="
# A Job spec is immutable. Remove the Job of the previous run first.
kube delete job "$JOB" -n "$NAMESPACE" --ignore-not-found --wait=true
render_job | kube apply -f -

deadline=$((SECONDS + MIGRATE_TIMEOUT + 30))
status=""
while [ "$SECONDS" -lt "$deadline" ]; do
  status="$(kube get job "$JOB" -n "$NAMESPACE" \
    -o jsonpath='{.status.succeeded}/{.status.failed}')"
  case "$status" in
    [1-9]*/*) break ;;
    */[1-9]*) break ;;
  esac
  sleep 5
done

kube logs -n "$NAMESPACE" "job/${JOB}" --all-containers=true || true

case "$status" in
  [1-9]*/*)
    echo "== Finance database migrations applied =="
    ;;
  *)
    echo "ERROR: Job ${NAMESPACE}/${JOB} did not complete (status succeeded/failed: ${status:-none})" >&2
    exit 1
    ;;
esac
