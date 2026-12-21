-- migrate:up

ALTER TABLE account ADD COLUMN delivery_revision bigint NOT NULL DEFAULT 1;
ALTER TABLE transaction ADD COLUMN delivery_revision bigint NOT NULL DEFAULT 1;
ALTER TABLE account_actual_target
  ADD COLUMN provider text NOT NULL DEFAULT 'actual' CHECK (provider <> ''),
  ADD COLUMN instance_id text,
  ADD COLUMN remote_account_id text,
  ADD COLUMN active boolean NOT NULL DEFAULT true,
  ADD COLUMN delivery_revision bigint NOT NULL DEFAULT 1;
UPDATE account_actual_target SET instance_id = actual_budget_id, remote_account_id = actual_account_id;
ALTER TABLE account_actual_target
  ALTER COLUMN instance_id SET NOT NULL,
  ALTER COLUMN remote_account_id SET NOT NULL,
  ALTER COLUMN actual_budget_id DROP NOT NULL,
  ALTER COLUMN actual_account_id DROP NOT NULL,
  ADD CONSTRAINT account_delivery_target_unique UNIQUE (account_id, provider, instance_id, remote_account_id),
  ADD CONSTRAINT account_delivery_actual_active CHECK (provider <> 'actual' OR active),
  ADD CONSTRAINT account_delivery_target_compat CHECK (
    (provider = 'actual' AND actual_budget_id = instance_id AND actual_account_id = remote_account_id
      AND actual_budget_id IS NOT NULL AND actual_account_id IS NOT NULL)
    OR (provider <> 'actual' AND actual_budget_id IS NULL AND actual_account_id IS NULL));

ALTER TABLE transaction_actual_sync
  ALTER COLUMN synced_at DROP NOT NULL,
  ADD COLUMN status text NOT NULL DEFAULT 'synced' CHECK (status IN ('reserved', 'dispatched', 'synced', 'review')),
  ADD COLUMN token uuid,
  ADD COLUMN operation text CHECK (operation IN ('create', 'update')),
  ADD COLUMN owner_ref text,
  ADD COLUMN stable_key text,
  ADD COLUMN provider text,
  ADD COLUMN instance_id text,
  ADD COLUMN remote_account_id text,
  ADD COLUMN remote_group_id text,
  ADD COLUMN remote_journal_id text,
  ADD COLUMN transaction_revision bigint,
  ADD COLUMN account_revision bigint,
  ADD COLUMN target_revision bigint,
  ADD COLUMN reason text CHECK (reason ~ '^[a-z][a-z0-9_]{0,79}$'),
  ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  ADD COLUMN dispatched_at timestamptz;
UPDATE transaction_actual_sync s SET provider = tgt.provider, instance_id = tgt.instance_id,
  remote_account_id = tgt.remote_account_id FROM account_actual_target tgt WHERE tgt.id = s.target_id;

CREATE FUNCTION delivery_sync_target_columns()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.instance_id := coalesce(NEW.instance_id, NEW.actual_budget_id);
    NEW.remote_account_id := coalesce(NEW.remote_account_id, NEW.actual_account_id);
  ELSIF NEW.provider = 'actual' THEN
    IF NEW.actual_budget_id IS DISTINCT FROM OLD.actual_budget_id THEN NEW.instance_id := NEW.actual_budget_id; END IF;
    IF NEW.actual_account_id IS DISTINCT FROM OLD.actual_account_id THEN NEW.remote_account_id := NEW.actual_account_id; END IF;
  END IF;
  IF NEW.provider = 'actual' THEN
    NEW.actual_budget_id := NEW.instance_id;
    NEW.actual_account_id := NEW.remote_account_id;
  ELSE
    NEW.actual_budget_id := NULL;
    NEW.actual_account_id := NULL;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER target_delivery_sync BEFORE INSERT OR UPDATE ON account_actual_target
FOR EACH ROW EXECUTE FUNCTION delivery_sync_target_columns();

CREATE FUNCTION delivery_guard_target()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.provider <> 'actual' AND EXISTS (SELECT 1 FROM transaction_actual_sync WHERE target_id = OLD.id) THEN
      RAISE EXCEPTION 'target has delivery history' USING ERRCODE = 'foreign_key_violation';
    END IF;
    RETURN OLD;
  END IF;
  IF (OLD.provider IS DISTINCT FROM NEW.provider OR OLD.instance_id IS DISTINCT FROM NEW.instance_id
      OR OLD.remote_account_id IS DISTINCT FROM NEW.remote_account_id OR OLD.account_id IS DISTINCT FROM NEW.account_id)
     AND (OLD.provider <> 'actual' OR NEW.provider <> 'actual') THEN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
      RAISE EXCEPTION 'delivery target identity changes require read committed isolation';
    END IF;
    IF EXISTS (SELECT 1 FROM transaction_actual_sync WHERE target_id = OLD.id) THEN
      RAISE EXCEPTION 'target identity has delivery history' USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER delivery_guard_target BEFORE UPDATE OR DELETE ON account_actual_target
FOR EACH ROW EXECUTE FUNCTION delivery_guard_target();

CREATE FUNCTION delivery_guard_transaction_delete()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM transaction_actual_sync s JOIN account_actual_target tgt ON tgt.id = s.target_id
             WHERE s.transaction_id = OLD.id AND tgt.provider <> 'actual') THEN
    RAISE EXCEPTION 'transaction has delivery history' USING ERRCODE = 'foreign_key_violation';
  END IF;
  RETURN OLD;
END;
$$;
CREATE TRIGGER delivery_guard_transaction_delete BEFORE DELETE ON transaction
FOR EACH ROW EXECUTE FUNCTION delivery_guard_transaction_delete();

CREATE FUNCTION delivery_guard_sync()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE target public.account_actual_target%ROWTYPE;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.provider <> 'actual' AND NOT (OLD.status = 'reserved' OR
      (OLD.status = 'review' AND OLD.remote_group_id IS NULL AND OLD.remote_journal_id IS NULL)) THEN
      RAISE EXCEPTION 'delivery history cannot be deleted' USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    RETURN OLD;
  END IF;
  SELECT * INTO target FROM public.account_actual_target WHERE id = NEW.target_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid delivery target'; END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.provider := coalesce(NEW.provider, target.provider);
    NEW.instance_id := coalesce(NEW.instance_id, target.instance_id);
    NEW.remote_account_id := coalesce(NEW.remote_account_id, target.remote_account_id);
  ELSIF OLD.status <> 'reserved'
    AND ROW(NEW.transaction_id, NEW.target_id, NEW.provider, NEW.instance_id, NEW.remote_account_id, NEW.stable_key)
        IS DISTINCT FROM ROW(OLD.transaction_id, OLD.target_id, OLD.provider, OLD.instance_id, OLD.remote_account_id, OLD.stable_key) THEN
    RAISE EXCEPTION 'delivery identity cannot change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.provider <> 'actual'
     AND NOT (OLD.status = NEW.status OR (OLD.status = 'reserved' AND NEW.status IN ('dispatched', 'review'))
              OR (OLD.status = 'dispatched' AND NEW.status IN ('synced', 'review'))
              OR (OLD.status = 'synced' AND NEW.status = 'review')
              OR (OLD.status = 'review' AND NEW.status = 'synced' AND pg_trigger_depth() > 1
                  AND current_user = pg_get_userbyid((SELECT relowner FROM pg_class WHERE oid = 'public.delivery_review_resolution'::regclass)))) THEN
    RAISE EXCEPTION 'invalid delivery state transition' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.provider IS DISTINCT FROM target.provider THEN
    RAISE EXCEPTION 'delivery provider does not match target' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.status IN ('reserved', 'dispatched') AND (
    NEW.token IS NULL OR NEW.operation IS NULL OR NEW.owner_ref IS NULL OR btrim(NEW.owner_ref) = ''
    OR NEW.stable_key IS NULL OR NEW.provider IS NULL OR NEW.instance_id IS NULL OR NEW.remote_account_id IS NULL
    OR NEW.transaction_revision IS NULL OR NEW.account_revision IS NULL OR NEW.target_revision IS NULL
    OR NEW.remote_group_id IS NOT NULL OR NEW.remote_journal_id IS NOT NULL
    OR (NEW.status = 'dispatched' AND NEW.dispatched_at IS NULL)) THEN
    RAISE EXCEPTION 'invalid active delivery state' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.status = 'synced' AND (NEW.token IS NOT NULL OR NEW.synced_at IS NULL
    OR ((NEW.remote_group_id IS NULL OR NEW.remote_journal_id IS NULL) AND NOT
        (NEW.provider = 'actual' AND NEW.remote_group_id IS NULL AND NEW.remote_journal_id IS NULL))
    OR (NEW.remote_group_id IS NOT NULL AND btrim(NEW.remote_group_id) = '')
    OR (NEW.remote_journal_id IS NOT NULL AND btrim(NEW.remote_journal_id) = '')) THEN
    RAISE EXCEPTION 'invalid synced delivery state' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.status = 'review' AND NEW.reason IS NULL THEN
    RAISE EXCEPTION 'review reason required' USING ERRCODE = 'check_violation';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.remote_group_id IS NOT NULL
     AND ROW(NEW.remote_group_id, NEW.remote_journal_id) IS DISTINCT FROM ROW(OLD.remote_group_id, OLD.remote_journal_id) THEN
    RAISE EXCEPTION 'remote identifiers cannot change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER delivery_guard_sync BEFORE INSERT OR UPDATE OR DELETE ON transaction_actual_sync
FOR EACH ROW EXECUTE FUNCTION delivery_guard_sync();

CREATE OR REPLACE FUNCTION tx_mark_dirty()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.uid IS DISTINCT FROM OLD.uid THEN
    RAISE EXCEPTION 'transaction identity cannot change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  NEW.delivery_revision := OLD.delivery_revision;
  IF NEW.amount_minor IS DISTINCT FROM OLD.amount_minor OR NEW.pending IS DISTINCT FROM OLD.pending
     OR NEW.description IS DISTINCT FROM OLD.description OR NEW.payee IS DISTINCT FROM OLD.payee
     OR NEW.notes IS DISTINCT FROM OLD.notes OR NEW.transaction_date IS DISTINCT FROM OLD.transaction_date
     OR NEW.account_id IS DISTINCT FROM OLD.account_id THEN
    DELETE FROM transaction_actual_sync s USING account_actual_target tgt
    WHERE s.transaction_id = NEW.id AND s.target_id = tgt.id AND tgt.provider = 'actual';
    NEW.delivery_revision := OLD.delivery_revision + 1;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE FUNCTION delivery_bump_revision()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.delivery_revision := OLD.delivery_revision;
  IF TG_TABLE_NAME = 'account' THEN
    IF NEW.currency IS DISTINCT FROM OLD.currency THEN NEW.delivery_revision := OLD.delivery_revision + 1; END IF;
  ELSIF ROW(NEW.provider, NEW.instance_id, NEW.remote_account_id, NEW.account_id, NEW.active)
        IS DISTINCT FROM ROW(OLD.provider, OLD.instance_id, OLD.remote_account_id, OLD.account_id, OLD.active) THEN
    NEW.delivery_revision := OLD.delivery_revision + 1;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER account_delivery_revision BEFORE UPDATE ON account FOR EACH ROW EXECUTE FUNCTION delivery_bump_revision();
CREATE TRIGGER target_delivery_revision BEFORE UPDATE ON account_actual_target FOR EACH ROW EXECUTE FUNCTION delivery_bump_revision();

CREATE VIEW account_delivery_target AS
SELECT id, account_id, provider, instance_id, remote_account_id, active, delivery_revision FROM account_actual_target;

CREATE OR REPLACE VIEW v_actual_pending AS
SELECT t.id, tgt.id AS target_id, tgt.actual_budget_id, tgt.actual_account_id AS account,
       t.transaction_date AS date, t.amount_minor AS amount, t.uid::text AS imported_id,
       coalesce(t.payee, t.description) AS payee_name, t.description AS imported_payee,
       t.notes, coalesce(NOT t.pending, true) AS cleared
FROM transaction t JOIN account_actual_target tgt ON tgt.account_id = t.account_id AND tgt.provider = 'actual'
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = tgt.id
WHERE s.transaction_id IS NULL;

CREATE VIEW v_delivery_pending AS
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

CREATE VIEW v_firefly_manual_review AS
SELECT t.id AS transaction_id, tgt.id AS target_id, s.provider, s.instance_id, s.stable_key, s.token, s.status, s.reason,
       s.remote_group_id, s.remote_journal_id, t.uid AS source_uid, t.account_id, tgt.account_id AS mapped_account_id,
       t.account_id = tgt.account_id AS mapping_matches, t.pending, tgt.active, t.transaction_date, t.amount_minor,
       t.description, t.payee, t.notes, a.currency, s.remote_account_id,
       t.delivery_revision AS transaction_revision, a.delivery_revision AS account_revision,
       tgt.delivery_revision AS target_revision, s.transaction_revision AS acknowledged_transaction_revision,
       s.account_revision AS acknowledged_account_revision, s.target_revision AS acknowledged_target_revision,
       s.owner_ref, s.dispatched_at, s.synced_at, s.created_at, s.updated_at
FROM transaction_actual_sync s JOIN transaction t ON t.id = s.transaction_id
JOIN account a ON a.id = t.account_id JOIN account_actual_target tgt ON tgt.id = s.target_id
WHERE s.provider = 'firefly' AND (s.status IN ('review', 'dispatched') OR
  (s.status = 'synced' AND (s.transaction_revision IS DISTINCT FROM t.delivery_revision
   OR s.account_revision IS DISTINCT FROM a.delivery_revision OR s.target_revision IS DISTINCT FROM tgt.delivery_revision)));

CREATE FUNCTION delivery_acquire(p_transaction_id bigint, p_target_id int)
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

CREATE FUNCTION delivery_dispatch(p_transaction_id bigint, p_target_id int, p_token uuid,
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

CREATE FUNCTION delivery_ack(p_transaction_id bigint, p_target_id int, p_token uuid, p_group_id text, p_journal_id text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; acct_revision bigint; item transaction_actual_sync%ROWTYPE;
BEGIN
  IF p_group_id IS NULL OR btrim(p_group_id) = '' OR p_journal_id IS NULL OR btrim(p_journal_id) = '' THEN
    RAISE EXCEPTION 'remote identifiers are required';
  END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid transaction'; END IF;
  SELECT delivery_revision INTO acct_revision FROM account WHERE id = source.account_id FOR SHARE;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid target'; END IF;
  SELECT * INTO item FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF NOT FOUND OR item.status <> 'dispatched' OR item.token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'invalid dispatched token'; END IF;
  IF item.remote_group_id IS NOT NULL AND (item.remote_group_id <> p_group_id OR item.remote_journal_id <> p_journal_id) THEN
    RAISE EXCEPTION 'remote identifiers do not match';
  END IF;
  UPDATE transaction_actual_sync SET status = 'synced', token = NULL, remote_group_id = p_group_id,
    remote_journal_id = p_journal_id, synced_at = now(), updated_at = clock_timestamp()
  WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
  RETURN source.account_id = target.account_id AND source.delivery_revision = item.transaction_revision
    AND acct_revision = item.account_revision AND target.delivery_revision = item.target_revision;
END;
$$;

CREATE FUNCTION delivery_release(p_transaction_id bigint, p_target_id int, p_token uuid)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id
    AND status = 'reserved' AND token = p_token;
  RETURN FOUND;
END;
$$;

CREATE FUNCTION delivery_review_record(p_transaction_id bigint, p_target_id int, p_token uuid, p_reason text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE source transaction%ROWTYPE; target account_actual_target%ROWTYPE; item transaction_actual_sync%ROWTYPE;
BEGIN
  IF p_reason IS NULL OR p_reason !~ '^[a-z][a-z0-9_]{0,79}$' THEN RAISE EXCEPTION 'invalid review reason'; END IF;
  SELECT * INTO source FROM transaction WHERE id = p_transaction_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid transaction'; END IF;
  SELECT * INTO target FROM account_actual_target WHERE id = p_target_id FOR SHARE;
  IF NOT FOUND OR target.provider = 'actual' THEN RAISE EXCEPTION 'invalid target'; END IF;
  SELECT * INTO item FROM transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF FOUND THEN
    IF p_token IS NOT NULL AND item.token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'invalid review token'; END IF;
    IF p_token IS NULL AND item.status IN ('reserved', 'dispatched') THEN RAISE EXCEPTION 'review token required'; END IF;
    IF item.status = 'review' AND item.reason = p_reason THEN RETURN p_transaction_id; END IF;
    UPDATE transaction_actual_sync SET status = 'review', reason = p_reason, updated_at = clock_timestamp()
    WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
  ELSE
    IF p_token IS NOT NULL THEN RAISE EXCEPTION 'invalid review token'; END IF;
    INSERT INTO transaction_actual_sync (transaction_id, target_id, status, reason, synced_at, provider, instance_id, remote_account_id, stable_key)
    VALUES (p_transaction_id, p_target_id, 'review', p_reason, NULL, target.provider, target.instance_id, target.remote_account_id,
      source.uid::text || ':' || target.id::text);
  END IF;
  RETURN p_transaction_id;
END;
$$;

CREATE VIEW delivery_review_resolution AS
SELECT transaction_id, target_id, status, remote_group_id, remote_journal_id,
       transaction_revision, account_revision, target_revision
FROM transaction_actual_sync WHERE status = 'review';
REVOKE ALL ON delivery_review_resolution FROM PUBLIC;

CREATE FUNCTION delivery_apply_review_resolution()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF OLD.status <> 'review' OR NEW.status <> 'synced'
     OR NEW.remote_group_id IS NULL OR btrim(NEW.remote_group_id) = ''
     OR NEW.remote_journal_id IS NULL OR btrim(NEW.remote_journal_id) = ''
     OR ((OLD.remote_group_id IS NOT NULL OR OLD.remote_journal_id IS NOT NULL)
         AND (OLD.remote_group_id IS DISTINCT FROM NEW.remote_group_id
              OR OLD.remote_journal_id IS DISTINCT FROM NEW.remote_journal_id)) THEN
    RAISE EXCEPTION 'invalid review resolution';
  END IF;
  UPDATE public.transaction_actual_sync SET status = 'synced', remote_group_id = NEW.remote_group_id,
    remote_journal_id = NEW.remote_journal_id, synced_at = now(), token = NULL, reason = NULL,
    transaction_revision = NEW.transaction_revision, account_revision = NEW.account_revision,
    target_revision = NEW.target_revision, updated_at = clock_timestamp()
  WHERE transaction_id = OLD.transaction_id AND target_id = OLD.target_id AND status = 'review';
  IF NOT FOUND THEN RAISE EXCEPTION 'review row is no longer available'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER delivery_apply_review_resolution INSTEAD OF UPDATE ON delivery_review_resolution
FOR EACH ROW EXECUTE FUNCTION delivery_apply_review_resolution();

CREATE FUNCTION delivery_review_resolve(p_transaction_id bigint, p_target_id int, p_action text,
  p_group_id text DEFAULT NULL, p_journal_id text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE source public.transaction%ROWTYPE; target public.account_actual_target%ROWTYPE;
        current_account_revision bigint; item public.transaction_actual_sync%ROWTYPE;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('retry', 'synced') THEN RAISE EXCEPTION 'invalid review action'; END IF;
  SELECT * INTO source FROM public.transaction WHERE id = p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid transaction'; END IF;
  SELECT delivery_revision INTO current_account_revision FROM public.account WHERE id = source.account_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid account'; END IF;
  SELECT * INTO target FROM public.account_actual_target WHERE id = p_target_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid target'; END IF;
  SELECT * INTO item FROM public.transaction_actual_sync
  WHERE transaction_id = p_transaction_id AND target_id = p_target_id FOR UPDATE;
  IF NOT FOUND OR item.status <> 'review' THEN RAISE EXCEPTION 'delivery row is not in review'; END IF;
  IF p_action = 'retry' THEN
    IF p_group_id IS NOT NULL OR p_journal_id IS NOT NULL THEN RAISE EXCEPTION 'retry does not accept remote identifiers'; END IF;
    IF item.remote_group_id IS NOT NULL OR item.remote_journal_id IS NOT NULL THEN
      RAISE EXCEPTION 'review with remote identifiers cannot be retried';
    END IF;
    DELETE FROM public.transaction_actual_sync WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
    RETURN 'retry';
  END IF;
  IF p_group_id IS NULL OR btrim(p_group_id) = '' OR p_journal_id IS NULL OR btrim(p_journal_id) = '' THEN
    RAISE EXCEPTION 'both remote identifiers are required';
  END IF;
  IF (item.remote_group_id IS NOT NULL OR item.remote_journal_id IS NOT NULL)
     AND (item.remote_group_id IS DISTINCT FROM p_group_id OR item.remote_journal_id IS DISTINCT FROM p_journal_id) THEN
    RAISE EXCEPTION 'remote identifiers do not match';
  END IF;
  UPDATE public.delivery_review_resolution SET status = 'synced', remote_group_id = p_group_id,
    remote_journal_id = p_journal_id, transaction_revision = source.delivery_revision,
    account_revision = current_account_revision, target_revision = target.delivery_revision
  WHERE transaction_id = p_transaction_id AND target_id = p_target_id;
  RETURN 'synced';
END;
$$;
REVOKE ALL ON FUNCTION delivery_review_resolve(bigint, int, text, text, text) FROM PUBLIC;

-- migrate:down

LOCK TABLE transaction, account, account_actual_target, transaction_actual_sync IN ACCESS EXCLUSIVE MODE NOWAIT;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM account_actual_target WHERE provider <> 'actual' OR NOT active)
     OR EXISTS (SELECT 1 FROM transaction_actual_sync s JOIN account_actual_target tgt ON tgt.id = s.target_id WHERE tgt.provider <> 'actual') THEN
    RAISE EXCEPTION 'rollback would discard delivery data';
  END IF;
END;
$$;
DROP FUNCTION delivery_review_resolve(bigint, int, text, text, text);
DROP VIEW delivery_review_resolution;
DROP FUNCTION delivery_apply_review_resolution();
DROP FUNCTION delivery_review_record(bigint, int, uuid, text);
DROP FUNCTION delivery_release(bigint, int, uuid);
DROP FUNCTION delivery_ack(bigint, int, uuid, text, text);
DROP FUNCTION delivery_dispatch(bigint, int, uuid, bigint, bigint, bigint, text);
DROP FUNCTION delivery_acquire(bigint, int);
DROP VIEW v_firefly_manual_review;
DROP VIEW v_delivery_pending;
DROP VIEW account_delivery_target;
DROP TRIGGER delivery_guard_sync ON transaction_actual_sync;
DROP TRIGGER delivery_guard_target ON account_actual_target;
DROP TRIGGER delivery_guard_transaction_delete ON transaction;
DROP TRIGGER account_delivery_revision ON account;
DROP TRIGGER target_delivery_revision ON account_actual_target;
DROP FUNCTION delivery_guard_sync();
DROP FUNCTION delivery_guard_target();
DROP FUNCTION delivery_guard_transaction_delete();
DROP FUNCTION delivery_bump_revision();
CREATE OR REPLACE VIEW v_actual_pending AS
SELECT t.id, tgt.id AS target_id, tgt.actual_budget_id, tgt.actual_account_id AS account,
       t.transaction_date AS date, t.amount_minor AS amount, t.uid::text AS imported_id,
       coalesce(t.payee, t.description) AS payee_name, t.description AS imported_payee,
       t.notes, coalesce(NOT t.pending, true) AS cleared
FROM transaction t JOIN account_actual_target tgt ON tgt.account_id = t.account_id
LEFT JOIN transaction_actual_sync s ON s.transaction_id = t.id AND s.target_id = tgt.id
WHERE s.transaction_id IS NULL;
CREATE OR REPLACE FUNCTION tx_mark_dirty()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.amount_minor IS DISTINCT FROM OLD.amount_minor OR NEW.pending IS DISTINCT FROM OLD.pending
     OR NEW.description IS DISTINCT FROM OLD.description OR NEW.payee IS DISTINCT FROM OLD.payee
     OR NEW.notes IS DISTINCT FROM OLD.notes OR NEW.transaction_date IS DISTINCT FROM OLD.transaction_date
     OR NEW.account_id IS DISTINCT FROM OLD.account_id THEN
    DELETE FROM transaction_actual_sync WHERE transaction_id = NEW.id;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
ALTER TABLE transaction_actual_sync ALTER COLUMN synced_at SET NOT NULL,
  DROP COLUMN status, DROP COLUMN token, DROP COLUMN operation, DROP COLUMN owner_ref, DROP COLUMN stable_key,
  DROP COLUMN provider, DROP COLUMN instance_id, DROP COLUMN remote_account_id, DROP COLUMN remote_group_id,
  DROP COLUMN remote_journal_id, DROP COLUMN transaction_revision, DROP COLUMN account_revision, DROP COLUMN target_revision,
  DROP COLUMN reason, DROP COLUMN created_at, DROP COLUMN updated_at, DROP COLUMN dispatched_at;
ALTER TABLE account_actual_target DROP CONSTRAINT account_delivery_target_unique, DROP CONSTRAINT account_delivery_target_compat;
DROP TRIGGER target_delivery_sync ON account_actual_target;
DROP FUNCTION delivery_sync_target_columns();
ALTER TABLE account_actual_target ALTER COLUMN actual_budget_id SET NOT NULL, ALTER COLUMN actual_account_id SET NOT NULL,
  DROP COLUMN instance_id, DROP COLUMN remote_account_id, DROP COLUMN active, DROP COLUMN provider, DROP COLUMN delivery_revision;
ALTER TABLE transaction DROP COLUMN delivery_revision;
ALTER TABLE account DROP COLUMN delivery_revision;
