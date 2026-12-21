CREATE FUNCTION pg_temp.check_create_only(ok boolean, message text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'firefly: %', message; END IF;
END;
$$;
BEGIN;
INSERT INTO bank (code, name) VALUES ('create-only', 'Create only') RETURNING id AS bank_id \gset
INSERT INTO account (bank_id, name, currency) VALUES (:bank_id, 'Source', 'USD') RETURNING id AS account_id \gset
INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id)
VALUES (:account_id, 'firefly', 'instance', 'remote') RETURNING id AS target_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description, pending)
VALUES (:account_id, '2026-01-01', -100, 'Create', false) RETURNING id AS tx_id \gset
SELECT transaction_revision AS tx_rev, account_revision AS account_rev, target_revision AS target_rev
FROM v_delivery_pending WHERE transaction_id = :tx_id AND target_id = :target_id \gset
SELECT delivery_acquire(:tx_id, :target_id) AS token \gset
SELECT pg_temp.check_create_only(delivery_dispatch(:tx_id, :target_id, :'token', :tx_rev, :account_rev, :target_rev, 'worker'), 'dispatch must succeed');
SELECT pg_temp.check_create_only(count(*) = 1 AND bool_and(status = 'dispatched'), 'dispatched row must be visible for review')
FROM v_firefly_manual_review WHERE transaction_id = :tx_id AND target_id = :target_id;
UPDATE transaction SET description = 'Changed in flight' WHERE id = :tx_id;
SELECT pg_temp.check_create_only(NOT delivery_ack(:tx_id, :target_id, :'token', 'group', 'journal'), 'stale ack must return false');
SELECT pg_temp.check_create_only(count(*) = 1 AND bool_and(status = 'synced') AND bool_and(remote_group_id = 'group'), 'stale ack must be visible and retain IDs')
FROM v_firefly_manual_review WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_create_only(count(*) = 0, 'correction must not create again')
FROM v_delivery_pending WHERE transaction_id = :tx_id AND target_id = :target_id;
SELECT pg_temp.check_create_only(delivery_acquire(:tx_id, :target_id) IS NULL, 'synced row must not be acquired');
CREATE FUNCTION pg_temp.reject_mapping_identity_change(p_target int)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    UPDATE account_delivery_target SET remote_account_id = 'changed' WHERE id = p_target;
    RAISE EXCEPTION 'delivery target identity changed';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
END;
$$;
SELECT pg_temp.reject_mapping_identity_change(:target_id);
UPDATE account_delivery_target SET active = false WHERE id = :target_id;
SELECT pg_temp.check_create_only(count(*) = 1 AND bool_and(remote_group_id = 'group'), 'mapping drift must retain review and IDs')
FROM v_firefly_manual_review WHERE transaction_id = :tx_id AND target_id = :target_id;
CREATE FUNCTION pg_temp.reject_history_loss(p_tx bigint, p_target int)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    DELETE FROM transaction_actual_sync WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'synced delivery was deleted';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
  BEGIN
    UPDATE transaction_actual_sync SET stable_key = 'different' WHERE transaction_id = p_tx AND target_id = p_target;
    RAISE EXCEPTION 'delivery identity changed';
  EXCEPTION WHEN integrity_constraint_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM transaction WHERE id = p_tx;
    RAISE EXCEPTION 'transaction with delivery was deleted';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END;
$$;
SELECT pg_temp.reject_history_loss(:tx_id, :target_id);
ROLLBACK;
