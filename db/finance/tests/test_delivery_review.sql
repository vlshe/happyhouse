CREATE FUNCTION pg_temp.check_review(ok boolean, message text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'delivery review: %', message; END IF;
END;
$$;
BEGIN;
INSERT INTO bank (code, name) VALUES ('review-test', 'Review test') RETURNING id AS bank_id \gset
INSERT INTO account (bank_id, name, currency) VALUES (:bank_id, 'Account', 'USD') RETURNING id AS account_id \gset
INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id)
VALUES (:account_id, 'firefly', 'instance', 'remote') RETURNING id AS target_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (:account_id, '2026-01-01', -100, 'Review') RETURNING id AS tx_id \gset
SELECT delivery_acquire(:tx_id, :target_id) AS token \gset
SELECT delivery_review_record(:tx_id, :target_id, :'token', 'duplicate_candidates') AS review_id \gset
SELECT updated_at AS review_updated FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id \gset
SELECT pg_temp.check_review(delivery_review_record(:tx_id, :target_id, NULL, 'duplicate_candidates') = :review_id,
  'repeated review must be idempotent');
SELECT pg_temp.check_review(updated_at = :'review_updated'::timestamptz, 'repeated review must not change timestamps')
FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_review(count(*) = 1 AND bool_and(status = 'review') AND bool_and(reason = 'duplicate_candidates'),
  'review must use the shared delivery row') FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_review(count(*) = 1 AND bool_and(reason = 'duplicate_candidates'), 'review must be visible')
FROM v_firefly_manual_review WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_review(delivery_acquire(:tx_id, :target_id) IS NULL, 'review cannot be acquired');
SELECT pg_temp.check_review(delivery_review_resolve(:tx_id, :target_id, 'retry') = 'retry', 'review without remote IDs must resolve to retry');
SELECT pg_temp.check_review(count(*) = 1, 'retry must make the pair deliverable again')
FROM v_delivery_pending WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_review(count(*) = 0, 'resolved retry must leave the review view')
FROM v_firefly_manual_review WHERE transaction_id = :tx_id AND target_id = :target_id;
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (:account_id, '2026-01-02', -200, 'Completed') RETURNING id AS completed_tx \gset
SELECT transaction_revision AS tx_rev, account_revision AS account_rev, target_revision AS target_rev
FROM v_delivery_pending WHERE transaction_id = :completed_tx AND target_id = :target_id \gset
SELECT delivery_acquire(:completed_tx, :target_id) AS completed_token \gset
SELECT pg_temp.check_review(delivery_dispatch(:completed_tx, :target_id, :'completed_token', :tx_rev, :account_rev, :target_rev, 'worker'), 'completed row must dispatch');
SELECT pg_temp.check_review(delivery_ack(:completed_tx, :target_id, :'completed_token', 'review-group', 'review-journal'), 'completed row must acknowledge');
SELECT delivery_review_record(:completed_tx, :target_id, NULL, 'manual_check') AS completed_review_id \gset
SELECT pg_temp.check_review(count(*) = 1 AND bool_and(status = 'review') AND bool_and(remote_group_id = 'review-group')
  AND bool_and(remote_journal_id = 'review-journal'), 'review must preserve completed remote IDs')
FROM transaction_actual_sync WHERE transaction_id = :completed_tx AND target_id = :target_id;
CREATE FUNCTION pg_temp.expect_resolve_error(p_tx bigint, p_target int, p_action text, p_group text, p_journal text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE failed boolean := false;
BEGIN
  BEGIN
    PERFORM delivery_review_resolve(p_tx, p_target, p_action, p_group, p_journal);
  EXCEPTION WHEN raise_exception THEN failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'invalid resolution unexpectedly succeeded'; END IF;
END;
$$;
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'retry', NULL, NULL);
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'synced', 'review-group', NULL);
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'synced', NULL, 'review-journal');
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'synced', ' ', 'review-journal');
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'retry', 'review-group', 'review-journal');
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'synced', 'different', 'review-journal');
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'invalid', NULL, NULL);
CREATE FUNCTION pg_temp.reject_direct_review_sync(p_tx bigint, p_target int)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    DELETE FROM transaction_actual_sync WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'review with remote IDs was deleted';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
  BEGIN
    UPDATE transaction_actual_sync SET status = 'synced', reason = NULL, token = NULL, synced_at = now()
    WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'direct review resolution unexpectedly succeeded';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
END;
$$;
SELECT pg_temp.reject_direct_review_sync(:completed_tx, :target_id);
SELECT pg_temp.check_review(delivery_review_resolve(:completed_tx, :target_id, 'synced', 'review-group', 'review-journal') = 'synced',
  'matching IDs must resolve to synced');
SELECT pg_temp.check_review(count(*) = 1 AND bool_and(status = 'synced') AND bool_and(reason IS NULL) AND bool_and(token IS NULL),
  'resolved row must retain synced state') FROM transaction_actual_sync WHERE transaction_id = :completed_tx AND target_id = :target_id;
SELECT pg_temp.check_review(count(*) = 0, 'resolved row must leave the review view')
FROM v_firefly_manual_review WHERE transaction_id = :completed_tx AND target_id = :target_id;
SELECT pg_temp.expect_resolve_error(:completed_tx, :target_id, 'retry', NULL, NULL);
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (:account_id, '2026-01-03', -300, 'Unconfirmed') RETURNING id AS unconfirmed_tx \gset
SELECT delivery_review_record(:unconfirmed_tx, :target_id, NULL, 'unknown_remote') AS unconfirmed_review \gset
SELECT pg_temp.check_review(delivery_review_resolve(:unconfirmed_tx, :target_id, 'synced', 'new-group', 'new-journal') = 'synced',
  'newly verified IDs must resolve to synced');
SELECT pg_temp.check_review(count(*) = 0, 'resolved unconfirmed row must leave the review view')
FROM v_firefly_manual_review WHERE transaction_id = :unconfirmed_tx AND target_id = :target_id;
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (:account_id, '2026-01-04', -400, 'Moved') RETURNING id AS moved_tx \gset
SELECT delivery_review_record(:moved_tx, :target_id, NULL, 'manual_check') AS moved_review \gset
INSERT INTO account (bank_id, name, currency) VALUES (:bank_id, 'Other', 'USD') RETURNING id AS other_account \gset
UPDATE transaction SET account_id = :other_account WHERE id = :moved_tx;
SELECT pg_temp.check_review(delivery_review_resolve(:moved_tx, :target_id, 'synced', 'moved-group', 'moved-journal') = 'synced',
  'moved review must resolve after operator verification');
SELECT pg_temp.check_review(count(*) = 0, 'resolved moved row must leave the review view')
FROM v_firefly_manual_review WHERE transaction_id = :moved_tx AND target_id = :target_id;
UPDATE transaction SET amount_minor = -401 WHERE id = :moved_tx;
SELECT pg_temp.check_review(count(*) = 1, 'later source changes must reopen manual review')
FROM v_firefly_manual_review WHERE transaction_id = :moved_tx AND target_id = :target_id;
CREATE ROLE finance_review_operator NOLOGIN;
CREATE ROLE finance_review_unprivileged NOLOGIN;
GRANT USAGE ON SCHEMA public TO finance_review_operator, finance_review_unprivileged;
GRANT EXECUTE ON FUNCTION delivery_review_resolve(bigint, int, text, text, text) TO finance_review_operator;
SELECT pg_temp.check_review(NOT has_function_privilege('finance_review_unprivileged', 'delivery_review_resolve(bigint,integer,text,text,text)', 'EXECUTE'),
  'unprivileged roles must not have resolution access');
SELECT pg_temp.check_review(NOT has_table_privilege('finance_review_operator', 'transaction_actual_sync', 'UPDATE')
  AND NOT has_table_privilege('finance_review_operator', 'delivery_review_resolution', 'UPDATE'),
  'operator must not need direct update privileges');
INSERT INTO transaction (account_id, transaction_date, amount_minor, description)
VALUES (:account_id, '2026-01-05', -500, 'Operator') RETURNING id AS operator_tx \gset
SELECT delivery_review_record(:operator_tx, :target_id, NULL, 'manual_check') AS operator_review \gset
SET LOCAL ROLE finance_review_operator;
SELECT delivery_review_resolve(:operator_tx, :target_id, 'synced', 'operator-group', 'operator-journal') AS operator_result \gset
RESET ROLE;
SELECT pg_temp.check_review(:'operator_result' = 'synced', 'execute-only operator must resolve reviews');
SELECT pg_temp.check_review(count(*) = 1 AND bool_and(remote_group_id = 'operator-group'), 'operator result must persist')
FROM transaction_actual_sync WHERE transaction_id = :operator_tx AND target_id = :target_id;
ROLLBACK;
