CREATE FUNCTION pg_temp.expect_delivery(ok boolean, message text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'delivery: %', message; END IF;
END;
$$;
BEGIN;
INSERT INTO bank (code, name) VALUES ('delivery-test', 'Delivery test') RETURNING id AS bank_id \gset
INSERT INTO account (bank_id, name, currency) VALUES (:bank_id, 'Source', 'USD') RETURNING id AS account_id \gset
INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
VALUES (:account_id, 'budget', 'actual') RETURNING id AS actual_id \gset
INSERT INTO account_delivery_target (account_id, provider, instance_id, remote_account_id)
VALUES (:account_id, 'firefly', 'instance', 'remote') RETURNING id AS target_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description, pending)
VALUES (:account_id, '2026-01-01', -100, 'Cleared', false) RETURNING id AS tx_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description, pending)
VALUES (:account_id, '2026-01-02', -200, 'Pending', true) RETURNING id AS pending_id \gset
INSERT INTO transaction (account_id, transaction_date, amount_minor, description, pending)
VALUES (:account_id, '2026-01-03', -300, 'Unknown', NULL) RETURNING id AS unknown_id \gset
SELECT pg_temp.expect_delivery(count(*) = 1, 'pending true must be eligible for Firefly')
FROM v_delivery_pending WHERE transaction_id = :pending_id AND target_id = :target_id;
SELECT delivery_acquire(:pending_id, :target_id) AS pending_token \gset
SELECT pg_temp.expect_delivery(:'pending_token' <> '', 'pending true must be acquirable for Firefly');
SELECT pg_temp.expect_delivery(
  delivery_dispatch(:pending_id, :target_id, :'pending_token'::uuid, 1, 1, 1, 'test-owner'),
  'pending true must be dispatchable for Firefly'
);
SELECT pg_temp.expect_delivery(count(*) = 1, 'pending null must be eligible for Firefly')
FROM v_delivery_pending WHERE transaction_id = :unknown_id AND target_id = :target_id;
SELECT pg_temp.expect_delivery(count(*) = 1, 'pending true must remain eligible for Actual')
FROM v_actual_pending WHERE id = :pending_id AND target_id = :actual_id;
INSERT INTO transaction_actual_sync (transaction_id,target_id,synced_at) VALUES (:tx_id,:actual_id,now())
ON CONFLICT (transaction_id,target_id) DO UPDATE SET synced_at = now();
INSERT INTO transaction_actual_sync (transaction_id,target_id,synced_at) VALUES (:tx_id,:actual_id,now())
ON CONFLICT (transaction_id,target_id) DO UPDATE SET synced_at = now();
SELECT pg_temp.expect_delivery(count(*) = 1 AND bool_and(status = 'synced'), 'Actual legacy upsert must remain compatible')
FROM transaction_actual_sync WHERE transaction_id = :tx_id AND target_id = :actual_id;
UPDATE transaction SET notes = 'Changed' WHERE id = :tx_id;
SELECT pg_temp.expect_delivery(count(*) = 1, 'Actual source changes must requeue')
FROM v_actual_pending WHERE id = :tx_id AND target_id = :actual_id;
ROLLBACK;
