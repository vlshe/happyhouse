#!/usr/bin/env bash
# Runs scripts/firefly-backfill.py as a one-shot Job inside the cluster.
# Run it with owner approval. Set DRY_RUN=1 or --dry-run to print manifests only.
#
# The Job runs in namespace n8n because Secret finance-db-secret lives there.
# It connects to Firefly through the internal service in namespace default.
# It requires Secret n8n/firefly-backfill-secret with key token.
# Create that secret with:
#   kubectl -n n8n create secret generic firefly-backfill-secret \
#     --from-literal=token="$FIREFLY_TOKEN"
#
# Optional arguments:
#   --workers N       Worker threads (default: 4)
#   --limit N         Maximum rows to process; 0 means all (default: 0)
#   --skip-search     Skip the pre-create external ID search
#   --timeout S       Job activeDeadlineSeconds (default: 21600)
#   --wait            Wait for the Job and follow its logs
#   --dry-run         Print ConfigMap and Job manifests without cluster changes
# Environment: KUBE_CONTEXT, FIREFLY_BACKFILL_JOB (default: firefly-backfill)
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

IMAGE="python:3.13-slim@sha256:608ead88b4be5e5f73e861b3fc7cc07076c9565a907051140a252e4d7be36534"
NAMESPACE="n8n"
CONFIGMAP="firefly-backfill-script"
JOB="${FIREFLY_BACKFILL_JOB:-firefly-backfill}"
DB_SECRET="finance-db-secret"
TOKEN_SECRET="firefly-backfill-secret"
BACKFILL_SCRIPT="scripts/firefly-backfill.py"
FIREFLY_URL="http://firefly-iii.default.svc.cluster.local:8080"

WORKERS=4
LIMIT=0
SKIP_SEARCH=0
DEADLINE=21600
WAIT=0

usage() {
  echo "Usage: $(basename "$0") [--workers N] [--limit N] [--skip-search] [--timeout S] [--wait] [--dry-run]"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --workers)
      WORKERS="${2:-}"
      shift 2
      ;;
    --limit)
      LIMIT="${2:-}"
      shift 2
      ;;
    --timeout)
      DEADLINE="${2:-}"
      shift 2
      ;;
    --skip-search)
      SKIP_SEARCH=1
      shift
      ;;
    --wait)
      WAIT=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$WORKERS" in ''|*[!0-9]*|0) echo "ERROR: --workers must be a positive integer" >&2; exit 2 ;; esac
case "$LIMIT" in ''|*[!0-9]*) echo "ERROR: --limit must be a non-negative integer" >&2; exit 2 ;; esac
case "$DEADLINE" in ''|*[!0-9]*|0) echo "ERROR: --timeout must be a positive integer" >&2; exit 2 ;; esac

BACKFILL_ARGS="--workers ${WORKERS} --limit ${LIMIT}"
if [ "$SKIP_SEARCH" = "1" ]; then
  BACKFILL_ARGS="${BACKFILL_ARGS} --skip-search"
fi

SCRIPT_SHA256="$(sha256sum "$BACKFILL_SCRIPT" | cut -c1-64)"

render_configmap() {
  kubectl create configmap "$CONFIGMAP" -n "$NAMESPACE" \
    --from-file="$BACKFILL_SCRIPT" --dry-run=client -o yaml
}

render_job() {
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/name: firefly-backfill
    app.kubernetes.io/part-of: happyhouse
spec:
  backoffLimit: 0
  activeDeadlineSeconds: ${DEADLINE}
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        app.kubernetes.io/name: firefly-backfill
        app.kubernetes.io/part-of: happyhouse
      annotations:
        happyhouse/backfill-sha256: "${SCRIPT_SHA256}"
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: firefly-backfill
          image: ${IMAGE}
          command:
            - /bin/sh
            - -c
          args:
            - |
              set -eu
              pip install --no-cache-dir --quiet --target=/tmp/pydeps 'psycopg[binary]==3.3.3' 'httpx==0.28.1'
              PYTHONPATH=/tmp/pydeps PYTHONDONTWRITEBYTECODE=1 exec python /scripts/firefly-backfill.py ${BACKFILL_ARGS}
          env:
            - name: HOME
              value: /tmp
            - name: TMPDIR
              value: /tmp
            - name: FIREFLY_URL
              value: ${FIREFLY_URL}
            - name: FIREFLY_TOKEN
              valueFrom:
                secretKeyRef:
                  name: ${TOKEN_SECRET}
                  key: token
            - name: PGHOST
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: host
            - name: PGPORT
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: port
            - name: PGUSER
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: username
            - name: PGPASSWORD
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: password
            - name: PGDATABASE
              valueFrom:
                secretKeyRef:
                  name: ${DB_SECRET}
                  key: database
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 512Mi
          volumeMounts:
            - name: script
              mountPath: /scripts
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: script
          configMap:
            name: ${CONFIGMAP}
        - name: tmp
          emptyDir: {}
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

echo "== Step 1: Check Secrets ${NAMESPACE}/${DB_SECRET} and ${NAMESPACE}/${TOKEN_SECRET} =="
if ! kube get secret "$DB_SECRET" -n "$NAMESPACE" >/dev/null; then
  echo "ERROR: Secret ${NAMESPACE}/${DB_SECRET} not found (run deploy-apps.sh first)" >&2
  exit 1
fi
if ! kube get secret "$TOKEN_SECRET" -n "$NAMESPACE" >/dev/null; then
  echo "ERROR: Secret ${NAMESPACE}/${TOKEN_SECRET} not found" >&2
  echo "Create it: kubectl -n ${NAMESPACE} create secret generic ${TOKEN_SECRET} --from-literal=token=\"\$FIREFLY_TOKEN\"" >&2
  exit 1
fi

echo "== Step 2: Apply ConfigMap ${NAMESPACE}/${CONFIGMAP} =="
render_configmap | kube apply -f -

echo "== Step 3: Run Job ${NAMESPACE}/${JOB} =="
kube delete job "$JOB" -n "$NAMESPACE" --ignore-not-found --wait=true
render_job | kube apply -f -

if [ "$WAIT" = "1" ]; then
  echo "== Waiting for Job ${NAMESPACE}/${JOB} =="
  deadline=$((SECONDS + DEADLINE + 60))
  status=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    status="$(kube get job "$JOB" -n "$NAMESPACE" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)"
    case "$status" in
      [1-9]*/*) break ;;
      */[1-9]*) break ;;
    esac
    sleep 5
  done
  kube logs -n "$NAMESPACE" "job/${JOB}" --all-containers=true || true
  case "$status" in
    [1-9]*/*) echo "== Firefly backfill Job completed ==" ;;
    *) echo "ERROR: Job ${NAMESPACE}/${JOB} did not complete (status succeeded/failed: ${status:-none})" >&2; exit 1 ;;
  esac
else
  echo "== Job started. Follow logs with: =="
  echo "kubectl -n ${NAMESPACE} logs -f job/${JOB}"
fi
