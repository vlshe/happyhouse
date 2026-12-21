#!/usr/bin/env python3
"""Multithreaded backfill from the finance PostgreSQL database to Firefly III.

Uses the same shared delivery callables as WF-5 (delivery_acquire,
delivery_dispatch, delivery_ack, delivery_release, delivery_review_record)
so it is safe to run alongside or before WF-5 without duplicate creates.
"""

import argparse
import os
import queue
import signal
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import httpx
import psycopg
from psycopg.rows import dict_row


CURRENCY_EXPONENTS = {
    "USD": 2, "EUR": 2, "UAH": 2, "GBP": 2, "CHF": 2, "PLN": 2, "CZK": 2,
    "SEK": 2, "NOK": 2, "DKK": 2, "CAD": 2, "AUD": 2, "NZD": 2, "SGD": 2,
    "HKD": 2, "CNY": 2, "RON": 2, "BGN": 2, "TRY": 2, "ZAR": 2, "BRL": 2,
    "MXN": 2, "INR": 2, "KRW": 0, "JPY": 0, "VND": 0, "CLP": 0, "ISK": 0,
    "BHD": 3, "IQD": 3, "JOD": 3, "KWD": 3, "LYD": 3, "OMR": 3, "TND": 3,
}


def build_payload(row):
    currency = str(row.get("currency") or "").upper()
    exponent = CURRENCY_EXPONENTS.get(currency)
    if exponent is None:
        return None, "unsupported_currency"

    try:
        amount_minor = int(str(row["amount_minor"]))
    except (KeyError, TypeError, ValueError):
        return None, "invalid_amount"

    if amount_minor == 0:
        return None, "zero_amount"

    negative = amount_minor < 0
    absolute = -amount_minor if negative else amount_minor
    base = 10 ** exponent
    whole, fraction = divmod(absolute, base)
    amount = str(whole) if exponent == 0 else f"{whole}.{fraction:0{exponent}d}"

    payee = row.get("payee") or ""
    raw_description = row.get("description") or ""
    counterparty = payee or raw_description
    description = raw_description or counterparty
    if not description:
        return None, "missing_description"

    split = {
        "type": "withdrawal" if negative else "deposit",
        "date": str(row["transaction_date"]),
        "amount": amount,
        "description": description,
        "currency_code": currency,
        "external_id": str(row["stable_key"]),
    }
    if negative:
        split["source_id"] = str(row["remote_account_id"])
        split["destination_name"] = counterparty
    else:
        split["source_name"] = counterparty
        split["destination_id"] = str(row["remote_account_id"])

    return {"transactions": [split], "apply_rules": False, "fire_webhooks": False}, None


def classify_search(status_code, body):
    if not (200 <= status_code < 300) or not isinstance(body, dict):
        return "retry", None, None
    data = body.get("data")
    pagination = (body.get("meta") or {}).get("pagination") if isinstance(body.get("meta"), dict) else None
    total = pagination.get("total") if isinstance(pagination, dict) else None
    if not isinstance(data, list) or not isinstance(total, int) or isinstance(total, bool) or total < 0:
        return "retry", None, None
    if total == 0:
        return "create", None, None
    if total > 1:
        return "ambiguous", None, None
    if not data:
        return "retry", None, None
    entry = data[0] if isinstance(data[0], dict) else {}
    attributes = entry.get("attributes") if isinstance(entry.get("attributes"), dict) else {}
    transactions = attributes.get("transactions") if isinstance(attributes.get("transactions"), list) else []
    journal_id = (
        str(transactions[0]["transaction_journal_id"])
        if transactions and isinstance(transactions[0], dict) and transactions[0].get("transaction_journal_id")
        else None
    )
    group_id = str(entry["id"]) if entry.get("id") else None
    if not group_id or not journal_id:
        return "invalid_match", None, None
    return "existing", group_id, journal_id


def parse_create_response(status_code, body):
    if not (200 <= status_code < 300) or not isinstance(body, dict):
        return None, None
    data = body.get("data") if isinstance(body.get("data"), dict) else None
    if not data:
        return None, None
    attributes = data.get("attributes") if isinstance(data.get("attributes"), dict) else {}
    transactions = attributes.get("transactions") if isinstance(attributes.get("transactions"), list) else []
    group_id = str(data["id"]) if data.get("id") else None
    journal_id = (
        str(transactions[0]["transaction_journal_id"])
        if transactions and isinstance(transactions[0], dict) and transactions[0].get("transaction_journal_id")
        else None
    )
    if not group_id or not journal_id:
        return None, None
    return group_id, journal_id


def process_one(conn, client, base_url, tx_id, target_id, owner_ref, skip_search, log_error):
    with conn.cursor() as cur:
        cur.execute("SELECT delivery_acquire(%s::bigint, %s::int)", (tx_id, target_id))
        token = cur.fetchone()[0]
    if token is None:
        return "skipped"

    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute(
            """
            SELECT s.transaction_id, s.target_id, s.token, s.stable_key, s.provider, s.instance_id,
                   s.remote_account_id, s.transaction_revision, s.account_revision, s.target_revision,
                   t.transaction_date::text AS transaction_date, t.amount_minor, t.description, t.payee,
                   acc.currency
            FROM transaction_actual_sync s
            JOIN transaction t ON t.id = s.transaction_id
            JOIN account acc ON acc.id = t.account_id
            WHERE s.transaction_id = %s AND s.target_id = %s AND s.token = %s AND s.status = 'reserved'
            """,
            (tx_id, target_id, token),
        )
        row = cur.fetchone()
    if row is None:
        return "skipped"

    payload, reason = build_payload(row)
    if reason is not None:
        with conn.cursor() as cur:
            cur.execute("SELECT delivery_review_record(%s::bigint, %s::int, %s::uuid, %s::text)", (tx_id, target_id, token, reason))
        return "reviewed"

    outcome = "create"
    group_id = None
    journal_id = None

    if not skip_search:
        try:
            resp = client.get(
                f"{base_url}/api/v1/search/transactions",
                params={"query": f'external_id_is:"{row["stable_key"]}"', "page": 1, "limit": 2},
            )
            body = resp.json()
            outcome, group_id, journal_id = classify_search(resp.status_code, body)
            if outcome == "retry":
                log_error(f"search returned status={resp.status_code} content_type={resp.headers.get('content-type', '')}")
        except (httpx.HTTPError, ValueError) as exc:
            log_error(f"search error: {type(exc).__name__}")
            outcome = "retry"

        if outcome == "retry":
            with conn.cursor() as cur:
                cur.execute("SELECT delivery_release(%s::bigint, %s::int, %s::uuid)", (tx_id, target_id, token))
            return "retried"

        if outcome in ("ambiguous", "invalid_match"):
            review_reason = "ambiguous_match" if outcome == "ambiguous" else "invalid_match"
            with conn.cursor() as cur:
                cur.execute("SELECT delivery_review_record(%s::bigint, %s::int, %s::uuid, %s::text)", (tx_id, target_id, token, review_reason))
            return "reviewed"

    with conn.cursor() as cur:
        cur.execute(
            "SELECT delivery_dispatch(%s::bigint, %s::int, %s::uuid, %s::bigint, %s::bigint, %s::bigint, %s::text)",
            (tx_id, target_id, token, row["transaction_revision"], row["account_revision"], row["target_revision"], owner_ref),
        )
        dispatched = cur.fetchone()[0]
    if not dispatched:
        with conn.cursor() as cur:
            cur.execute("SELECT delivery_release(%s::bigint, %s::int, %s::uuid)", (tx_id, target_id, token))
        return "retried"

    if outcome == "create":
        try:
            resp = client.post(f"{base_url}/api/v1/transactions", json=payload)
            try:
                body = resp.json()
            except ValueError:
                body = None
            group_id, journal_id = parse_create_response(resp.status_code, body)
            if not group_id or not journal_id:
                log_error(f"create returned status={resp.status_code} content_type={resp.headers.get('content-type', '')}")
                review_reason = "create_rejected" if 400 <= resp.status_code < 500 else "create_failed"
                with conn.cursor() as cur:
                    cur.execute("SELECT delivery_review_record(%s::bigint, %s::int, %s::uuid, %s::text)", (tx_id, target_id, token, review_reason))
                return "reviewed"
        except (httpx.HTTPError, ValueError) as exc:
            log_error(f"create error: {type(exc).__name__}")
            with conn.cursor() as cur:
                cur.execute("SELECT delivery_review_record(%s::bigint, %s::int, %s::uuid, %s::text)", (tx_id, target_id, token, "create_failed"))
            return "reviewed"

    with conn.cursor() as cur:
        cur.execute(
            "SELECT delivery_ack(%s::bigint, %s::int, %s::uuid, %s::text, %s::text)",
            (tx_id, target_id, token, group_id, journal_id),
        )
        cur.fetchone()
    return "adopted" if outcome == "existing" else "synced"


def connect_db(db_url):
    if db_url:
        return psycopg.connect(db_url, autocommit=True)
    return psycopg.connect("", autocommit=True)


def has_db_config(db_url):
    if db_url:
        return True
    return all(os.environ.get(name) for name in ("PGHOST", "PGDATABASE", "PGUSER"))


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Multithreaded Firefly III backfill from the finance PostgreSQL ledger.")
    parser.add_argument("--db-url", default=os.environ.get("FINANCE_DATABASE_URL"), help="PostgreSQL connection URL (or FINANCE_DATABASE_URL)")
    parser.add_argument("--firefly-url", default=os.environ.get("FIREFLY_URL"), help="Firefly III base URL (or FIREFLY_URL)")
    parser.add_argument("--firefly-token", default=os.environ.get("FIREFLY_TOKEN"), help="Firefly III personal access token (or FIREFLY_TOKEN)")
    parser.add_argument("--instance-id", default="firefly-iii", help="Target instance_id (default: firefly-iii)")
    parser.add_argument("--workers", type=int, default=4, help="Worker thread count (default: 4)")
    parser.add_argument("--batch-size", type=int, default=500, help="Candidate rows fetched per DB query (default: 500)")
    parser.add_argument("--limit", type=int, default=0, help="Maximum rows to process; 0 means all (default: 0)")
    parser.add_argument("--timeout", type=float, default=60.0, help="HTTP request timeout in seconds (default: 60)")
    parser.add_argument("--owner-ref", default="firefly-backfill", help="Owner label stored on dispatched rows")
    parser.add_argument("--skip-search", action="store_true", help="Skip pre-create external_id search (only safe on an empty Firefly instance)")
    parser.add_argument("--dry-run", action="store_true", help="Count pending rows and exit without modifying Firefly or PostgreSQL")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv if argv is not None else sys.argv[1:])
    if not has_db_config(args.db_url):
        print("ERROR: --db-url/FINANCE_DATABASE_URL or PGHOST/PGDATABASE/PGUSER is required", file=sys.stderr)
        return 2
    if not args.dry_run and (not args.firefly_url or not args.firefly_token):
        print("ERROR: --firefly-url/FIREFLY_URL and --firefly-token/FIREFLY_TOKEN are required", file=sys.stderr)
        return 2
    if args.workers < 1 or args.batch_size < 1:
        print("ERROR: --workers and --batch-size must be >= 1", file=sys.stderr)
        return 2

    base_url = (args.firefly_url or "").rstrip("/")
    stop_event = threading.Event()

    def handle_signal(_signum, _frame):
        if not stop_event.is_set():
            print("\nStopping after in-flight requests finish...", file=sys.stderr)
            stop_event.set()

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    with connect_db(args.db_url) as main_conn:
        with main_conn.cursor() as cur:
            cur.execute(
                "SELECT count(*) FROM v_delivery_pending WHERE provider = 'firefly' AND instance_id = %s",
                (args.instance_id,),
            )
            total_pending = cur.fetchone()[0]

        if args.dry_run:
            print(f"dry-run: {total_pending} pending Firefly rows for instance '{args.instance_id}'")
            return 0

        with main_conn.cursor() as cur:
            cur.execute(
                """
                WITH stale AS (
                  SELECT transaction_id, target_id, token
                  FROM transaction_actual_sync
                  WHERE status = 'reserved' AND provider = 'firefly' AND instance_id = %s
                    AND updated_at < clock_timestamp() - interval '30 minutes'
                  FOR UPDATE
                ), released AS (
                  SELECT delivery_release(s.transaction_id, s.target_id, s.token) FROM stale s
                )
                SELECT count(*) FROM released
                """,
                (args.instance_id,),
            )
            stale_released = cur.fetchone()[0]
        if stale_released:
            print(f"Released {stale_released} stale reservations.", file=sys.stderr)

        target_total = min(total_pending, args.limit) if args.limit > 0 else total_pending
        print(
            f"Starting backfill: {target_total} rows ({total_pending} pending), "
            f"workers={args.workers}, skip_search={args.skip_search}",
            file=sys.stderr,
        )

        counts = {"synced": 0, "adopted": 0, "reviewed": 0, "retried": 0, "skipped": 0}
        counts_lock = threading.Lock()
        error_logs = [0]
        work_queue = queue.Queue(maxsize=args.workers * 4)
        start_time = time.monotonic()
        last_report = [start_time]

        def log_error(message):
            with counts_lock:
                if error_logs[0] < 10:
                    error_logs[0] += 1
                    print(f"error: {message}", file=sys.stderr)

        def report_progress(force=False):
            now = time.monotonic()
            if not force and now - last_report[0] < 10.0:
                return
            last_report[0] = now
            done = sum(counts.values())
            elapsed = max(now - start_time, 0.001)
            rate = done / elapsed
            remaining = max(target_total - done, 0)
            eta_min = (remaining / rate / 60.0) if rate > 0 else 0.0
            print(
                f"progress: {done}/{target_total} "
                f"(synced={counts['synced']} adopted={counts['adopted']} reviewed={counts['reviewed']} "
                f"retried={counts['retried']} skipped={counts['skipped']}) "
                f"rate={rate:.1f}/s eta={eta_min:.1f}m",
                file=sys.stderr,
            )

        def worker():
            headers = {
                "Authorization": f"Bearer {args.firefly_token}",
                "Accept": "application/json",
            }
            with connect_db(args.db_url) as conn, httpx.Client(
                headers=headers, timeout=args.timeout
            ) as client:
                while True:
                    item = work_queue.get()
                    if item is None:
                        work_queue.task_done()
                        break
                    tx_id, target_id = item
                    try:
                        status = process_one(
                            conn, client, base_url, tx_id, target_id, args.owner_ref, args.skip_search, log_error
                        )
                    except Exception as exc:
                        print(f"worker error on tx={tx_id} target={target_id}: {type(exc).__name__}", file=sys.stderr)
                        status = "retried"
                    with counts_lock:
                        counts[status] += 1
                        report_progress()
                    work_queue.task_done()

        with ThreadPoolExecutor(max_workers=args.workers) as pool:
            futures = [pool.submit(worker) for _ in range(args.workers)]
            last_tx_id = 0
            last_target_id = 0
            enqueued = 0

            while not stop_event.is_set():
                fetch_limit = args.batch_size
                if args.limit > 0:
                    fetch_limit = min(fetch_limit, args.limit - enqueued)
                    if fetch_limit <= 0:
                        break
                with main_conn.cursor() as cur:
                    cur.execute(
                        """
                        SELECT transaction_id, target_id
                        FROM v_delivery_pending
                        WHERE provider = 'firefly' AND instance_id = %s
                          AND (transaction_id, target_id) > (%s, %s)
                        ORDER BY transaction_id, target_id
                        LIMIT %s
                        """,
                        (args.instance_id, last_tx_id, last_target_id, fetch_limit),
                    )
                    rows = cur.fetchall()
                if not rows:
                    break
                for tx_id, target_id in rows:
                    if stop_event.is_set():
                        break
                    work_queue.put((tx_id, target_id))
                    last_tx_id = tx_id
                    last_target_id = target_id
                    enqueued += 1

            for _ in range(args.workers):
                work_queue.put(None)
            work_queue.join()
            for fut in futures:
                fut.result()

        with counts_lock:
            report_progress(force=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
