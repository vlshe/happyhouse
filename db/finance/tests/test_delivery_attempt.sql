CREATE FUNCTION pg_temp.expect_attempt(ok boolean, message text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'delivery attempt: %', message; END IF;
END;
$$;
BEGIN;
INSERT INTO bank (code, name) VALUES ('attempt-test', 'Attempt test') RETURNING id AS bank_id \gset
INSERT INTO account (bank_id, name, currency) VALUES (:bank_id, 'Account', 'USD') RETURNING id AS account_id \gset
INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id)
VALUES (:account_id, 'firefly', 'instance', 'remote') RETURNING id AS target_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description, pending)
VALUES (:account_id, '2026-01-01', -100, 'Attempt', false) RETURNING id AS tx_id \gset
SELECT transaction_revision AS tx_rev, account_revision AS account_rev, target_revision AS target_rev
FROM v_delivery_pending WHERE transaction_id = :tx_id AND target_id = :target_id \gset
SELECT delivery_acquire(:tx_id, :target_id) AS token \gset
SELECT pg_temp.expect_attempt(count(*) = 1 AND bool_and(status = 'reserved') AND bool_and(token = :'token'::uuid),
  'acquire must reserve the single row') FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.expect_attempt(delivery_acquire(:tx_id, :target_id) IS NULL, 'live reservation cannot be stolen');
SELECT pg_temp.expect_attempt(NOT delivery_dispatch(:tx_id, :target_id, gen_random_uuid(), :tx_rev, :account_rev, :target_rev, 'worker'), 'wrong token cannot dispatch');
SELECT pg_temp.expect_attempt(NOT delivery_dispatch(:tx_id, :target_id, :'token', :tx_rev + 1, :account_rev, :target_rev, 'worker'), 'wrong revision cannot dispatch');
SELECT pg_temp.expect_attempt(delivery_release(:tx_id, :target_id, :'token'), 'reserved row can be released');
SELECT pg_temp.expect_attempt(count(*) = 0, 'release must delete the reservation') FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT delivery_acquire(:tx_id, :target_id) AS old_token \gset
UPDATE transaction_actual_sync SET updated_at = clock_timestamp() - interval '31 minutes' WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT delivery_acquire(:tx_id, :target_id) AS new_token \gset
SELECT pg_temp.expect_attempt(:'old_token'::uuid <> :'new_token'::uuid, 'stale reservation must get a new token');
SELECT pg_temp.expect_attempt(NOT delivery_dispatch(:tx_id, :target_id, :'old_token', :tx_rev, :account_rev, :target_rev, 'worker'), 'old token cannot dispatch');
SELECT pg_temp.expect_attempt(delivery_dispatch(:tx_id, :target_id, :'new_token', :tx_rev, :account_rev, :target_rev, 'worker'), 'current reservation must dispatch');
UPDATE transaction_actual_sync SET updated_at = clock_timestamp() - interval '31 minutes' WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.expect_attempt(delivery_acquire(:tx_id, :target_id) IS NULL, 'dispatched row cannot be stolen');
SELECT pg_temp.expect_attempt(NOT delivery_release(:tx_id, :target_id, :'new_token'), 'dispatched row cannot be released');
CREATE FUNCTION pg_temp.cannot_delete_dispatched(p_tx bigint, p_target int)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    DELETE FROM transaction_actual_sync WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'dispatched row was deleted';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
  BEGIN
    UPDATE transaction_actual_sync SET status = 'reserved' WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'dispatched row reverted to reserved';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
END;
$$;
SELECT pg_temp.cannot_delete_dispatched(:tx_id, :target_id);
CREATE FUNCTION pg_temp.reject_wrong_ack(p_tx bigint, p_target int)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE rejected boolean := false;
BEGIN
  BEGIN
    PERFORM delivery_ack(p_tx, p_target, gen_random_uuid(), 'group', 'journal');
  EXCEPTION WHEN raise_exception THEN rejected := true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'wrong ack token was accepted'; END IF;
END;
$$;
SELECT pg_temp.reject_wrong_ack(:tx_id, :target_id);
SELECT pg_temp.expect_attempt(delivery_ack(:tx_id, :target_id, :'new_token', 'group', 'journal'), 'unchanged dispatch must acknowledge');
SELECT pg_temp.expect_attempt(count(*) = 1 AND bool_and(status = 'synced') AND bool_and(token IS NULL)
  AND bool_and(remote_group_id = 'group') AND bool_and(remote_journal_id = 'journal'), 'ack must store remote IDs')
FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.expect_attempt(delivery_acquire(:tx_id, :target_id) IS NULL, 'synced row cannot be acquired again');
SELECT pg_temp.expect_attempt(count(*) = 0, 'synced row is not pending') FROM v_delivery_pending WHERE transaction_id = :tx_id AND target_id = :target_id;
ROLLBACK;
