-- migrate:up

CREATE OR REPLACE VIEW v_delivery_pending AS
SELECT t.id AS transaction_id, tgt.id AS target_id, tgt.provider, tgt.instance_id, tgt.remote_account_id,
       t.uid AS source_uid, t.uid::text || ':' || tgt.id::text AS stable_key,
       t.transaction_date, t.amount_minor, t.description, t.payee, t.notes, t.pending, a.currency,
       t.delivery_revision AS transaction_revision, a.delivery_revision AS account_revision,
       tgt.delivery_revision AS target_revision, s.status, s.token, s.remote_group_id, s.remote_journal_id,
       s.updated_at AS sync_updated_at
FROM transaction t JOIN account a ON a.id = t.account_id
JOIN account_actual_target tgt ON tgt.account_id = t.account_id
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = tgt.id
WHERE tgt.active
  AND (s.transaction_id IS NULL OR (s.status = 'reserved' AND s.updated_at < clock_timestamp() - interval '30 minutes'))
  AND (tgt.provider <> 'firefly' OR NOT EXISTS (
    SELECT 1 FROM transaction_actual_sync prior JOIN account_actual_target old_target ON old_target.id = prior.target_id
    WHERE prior.transaction_id = t.id AND old_target.provider = 'firefly' AND old_target.instance_id = tgt.instance_id
      AND old_target.id <> tgt.id AND prior.status IN ('reserved', 'dispatched', 'synced', 'review')
  ));

CREATE OR REPLACE FUNCTION delivery_acquire(p_transaction_id bigint, p_target_id int)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; acct_revision bigint; row_state transaction_actual_sync%ROWTYPE; new_token uuid;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION 'delivery acquisition requires read committed isolation'; END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT delivery_revision INTO acct_revision FROM account WHERE id = source.account_id FOR SHARE;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR UPDATE;
  IF NOT FOUND OR target.account_id <> source.account_id OR NOT target.active OR target.provider = 'actual' THEN RETURN NULL; END IF;
  SELECT * INTO row_state FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF FOUND THEN
    IF row_state.status <> 'reserved' OR row_state.updated_at >= clock_timestamp() - interval '30 minutes' THEN RETURN NULL; END IF;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM v_delivery_pending WHERE transaction_id = p_transaction_id AND target_id = p_target_id) THEN RETURN NULL; END IF;
  END IF;
  new_token := gen_random_uuid();
  INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at, status, token, operation, owner_ref, stable_key,
    provider, instance_id, remote_account_id, transaction_revision, account_revision, target_revision, updated_at)
  VALUES (source.id, target.id, NULL, 'reserved', new_token, 'create', 'reserved', source.uid::text || ':' || target.id::text,
    target.provider, target.instance_id, target.remote_account_id, source.delivery_revision, acct_revision, target.delivery_revision, clock_timestamp())
  ON CONFLICT (transaction_id, target_id) DO UPDATE SET token = EXCLUDED.token, operation = EXCLUDED.operation,
    owner_ref = EXCLUDED.owner_ref, stable_key = EXCLUDED.stable_key, provider = EXCLUDED.provider,
    instance_id = EXCLUDED.instance_id, remote_account_id = EXCLUDED.remote_account_id,
    transaction_revision = EXCLUDED.transaction_revision, account_revision = EXCLUDED.account_revision,
    target_revision = EXCLUDED.target_revision, updated_at = EXCLUDED.updated_at, dispatched_at = NULL;
  RETURN new_token;
END;
$$;

CREATE OR REPLACE FUNCTION delivery_dispatch(p_transaction_id bigint, p_target_id int, p_token uuid,
  p_transaction_revision bigint, p_account_revision bigint, p_target_revision bigint, p_owner_ref text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; acct_revision bigint; item transaction_actual_sync%ROWTYPE;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION 'delivery dispatch requires read committed isolation'; END IF;
  IF p_owner_ref IS NULL OR btrim(p_owner_ref) = '' THEN RAISE EXCEPTION 'delivery owner is required'; END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT delivery_revision INTO acct_revision FROM account WHERE id = source.account_id FOR SHARE;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT * INTO item FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF NOT FOUND OR item.status <> 'reserved' OR item.token IS DISTINCT FROM p_token OR target.provider = 'actual'
     OR target.account_id <> source.account_id OR NOT target.active
     OR source.delivery_revision IS DISTINCT FROM p_transaction_revision OR acct_revision IS DISTINCT FROM p_account_revision
     OR target.delivery_revision IS DISTINCT FROM p_target_revision THEN RETURN false; END IF;
  UPDATE transaction_actual_sync SET status = 'dispatched', operation = 'create', owner_ref = p_owner_ref,
    stable_key = source.uid::text || ':' || target.id::text, provider = target.provider,
    instance_id = target.instance_id, remote_account_id = target.remote_account_id,
    transaction_revision = source.delivery_revision, account_revision = acct_revision, target_revision = target.delivery_revision,
    dispatched_at = clock_timestamp(), updated_at = clock_timestamp()
  WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
  RETURN true;
END;
$$;

-- migrate:down

CREATE OR REPLACE VIEW v_delivery_pending AS
SELECT t.id AS transaction_id, tgt.id AS target_id, tgt.provider, tgt.instance_id, tgt.remote_account_id,
       t.uid AS source_uid, t.uid::text || ':' || tgt.id::text AS stable_key,
       t.transaction_date, t.amount_minor, t.description, t.payee, t.notes, t.pending, a.currency,
       t.delivery_revision AS transaction_revision, a.delivery_revision AS account_revision,
       tgt.delivery_revision AS target_revision, s.status, s.token, s.remote_group_id, s.remote_journal_id,
       s.updated_at AS sync_updated_at
FROM transaction t JOIN account a ON a.id = t.account_id
JOIN account_actual_target tgt ON tgt.account_id = t.account_id
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = tgt.id
WHERE tgt.active AND (tgt.provider <> 'firefly' OR t.pending IS NOT TRUE)
  AND (s.transaction_id IS NULL OR (s.status = 'reserved' AND s.updated_at < clock_timestamp() - interval '30 minutes'))
  AND (tgt.provider <> 'firefly' OR NOT EXISTS (
    SELECT 1 FROM transaction_actual_sync prior JOIN account_actual_target old_target ON old_target.id = prior.target_id
    WHERE prior.transaction_id = t.id AND old_target.provider = 'firefly' AND old_target.instance_id = tgt.instance_id
      AND old_target.id <> tgt.id AND prior.status IN ('reserved', 'dispatched', 'synced', 'review')
  ));

CREATE OR REPLACE FUNCTION delivery_acquire(p_transaction_id bigint, p_target_id int)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; acct_revision bigint; row_state transaction_actual_sync%ROWTYPE; new_token uuid;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION 'delivery acquisition requires read committed isolation'; END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT delivery_revision INTO acct_revision FROM account WHERE id = source.account_id FOR SHARE;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR UPDATE;
  IF NOT FOUND OR target.account_id <> source.account_id OR NOT target.active OR target.provider = 'actual'
     OR (target.provider = 'firefly' AND source.pending IS TRUE) THEN RETURN NULL; END IF;
  SELECT * INTO row_state FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF FOUND THEN
    IF row_state.status <> 'reserved' OR row_state.updated_at >= clock_timestamp() - interval '30 minutes' THEN RETURN NULL; END IF;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM v_delivery_pending WHERE transaction_id = p_transaction_id AND target_id = p_target_id) THEN RETURN NULL; END IF;
  END IF;
  new_token := gen_random_uuid();
  INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at, status, token, operation, owner_ref, stable_key,
    provider, instance_id, remote_account_id, transaction_revision, account_revision, target_revision, updated_at)
  VALUES (source.id, target.id, NULL, 'reserved', new_token, 'create', 'reserved', source.uid::text || ':' || target.id::text,
    target.provider, target.instance_id, target.remote_account_id, source.delivery_revision, acct_revision, target.delivery_revision, clock_timestamp())
  ON CONFLICT (transaction_id, target_id) DO UPDATE SET token = EXCLUDED.token, operation = EXCLUDED.operation,
    owner_ref = EXCLUDED.owner_ref, stable_key = EXCLUDED.stable_key, provider = EXCLUDED.provider,
    instance_id = EXCLUDED.instance_id, remote_account_id = EXCLUDED.remote_account_id,
    transaction_revision = EXCLUDED.transaction_revision, account_revision = EXCLUDED.account_revision,
    target_revision = EXCLUDED.target_revision, updated_at = EXCLUDED.updated_at, dispatched_at = NULL;
  RETURN new_token;
END;
$$;

CREATE OR REPLACE FUNCTION delivery_dispatch(p_transaction_id bigint, p_target_id int, p_token uuid,
  p_transaction_revision bigint, p_account_revision bigint, p_target_revision bigint, p_owner_ref text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; acct_revision bigint; item transaction_actual_sync%ROWTYPE;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION 'delivery dispatch requires read committed isolation'; END IF;
  IF p_owner_ref IS NULL OR btrim(p_owner_ref) = '' THEN RAISE EXCEPTION 'delivery owner is required'; END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT delivery_revision INTO acct_revision FROM account WHERE id = source.account_id FOR SHARE;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT * INTO item FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF NOT FOUND OR item.status <> 'reserved' OR item.token IS DISTINCT FROM p_token OR target.provider = 'actual'
     OR target.account_id <> source.account_id OR NOT target.active OR (target.provider = 'firefly' AND source.pending IS TRUE)
     OR source.delivery_revision IS DISTINCT FROM p_transaction_revision OR acct_revision IS DISTINCT FROM p_account_revision
     OR target.delivery_revision IS DISTINCT FROM p_target_revision THEN RETURN false; END IF;
  UPDATE transaction_actual_sync SET status = 'dispatched', operation = 'create', owner_ref = p_owner_ref,
    stable_key = source.uid::text || ':' || target.id::text, provider = target.provider,
    instance_id = target.instance_id, remote_account_id = target.remote_account_id,
    transaction_revision = source.delivery_revision, account_revision = acct_revision, target_revision = target.delivery_revision,
    dispatched_at = clock_timestamp(), updated_at = clock_timestamp()
  WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
  RETURN true;
END;
$$;
