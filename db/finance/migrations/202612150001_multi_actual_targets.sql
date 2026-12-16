-- migrate:up

CREATE TABLE account_actual_target (
  id                serial PRIMARY KEY,
  account_id        int NOT NULL REFERENCES account (id) ON DELETE CASCADE,
  actual_budget_id  text NOT NULL,
  actual_account_id text NOT NULL,
  UNIQUE (account_id, actual_budget_id, actual_account_id)
);

COMMENT ON TABLE account_actual_target IS 'Maps a bank account to one or more target Actual Budget accounts.';
COMMENT ON COLUMN account_actual_target.actual_budget_id IS 'Actual Budget sync ID of the target budget file.';
COMMENT ON COLUMN account_actual_target.actual_account_id IS 'Actual Budget UUID of the target account.';

CREATE TABLE transaction_actual_sync (
  transaction_id bigint NOT NULL REFERENCES transaction (id) ON DELETE CASCADE,
  target_id      int NOT NULL REFERENCES account_actual_target (id) ON DELETE CASCADE,
  synced_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (transaction_id, target_id)
);

COMMENT ON TABLE transaction_actual_sync IS 'Tracks the last successful push of each transaction to each Actual Budget target.';

CREATE INDEX tx_actual_sync_target_idx
  ON transaction_actual_sync (target_id);

-- Backfill existing single-target mappings and sync timestamps.
INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
SELECT id, actual_budget_id, actual_account_id
FROM account
WHERE actual_budget_id IS NOT NULL
  AND actual_account_id IS NOT NULL;

INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
SELECT t.id, tgt.id, t.actual_synced_at
FROM transaction t
JOIN account_actual_target tgt ON tgt.account_id = t.account_id
WHERE t.actual_synced_at IS NOT NULL;

DROP VIEW IF EXISTS v_actual_pending;
DROP INDEX IF EXISTS tx_actual_pending;

ALTER TABLE account
  DROP COLUMN actual_budget_id,
  DROP COLUMN actual_account_id;

ALTER TABLE transaction
  DROP COLUMN actual_synced_at;

-- Bump updated_at and clear per-target sync records when a material field changes.
CREATE OR REPLACE FUNCTION tx_mark_dirty()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.amount_minor IS DISTINCT FROM OLD.amount_minor
     OR NEW.pending IS DISTINCT FROM OLD.pending
     OR NEW.description IS DISTINCT FROM OLD.description
     OR NEW.payee IS DISTINCT FROM OLD.payee
     OR NEW.notes IS DISTINCT FROM OLD.notes
     OR NEW.transaction_date IS DISTINCT FROM OLD.transaction_date
     OR NEW.account_id IS DISTINCT FROM OLD.account_id THEN
    DELETE FROM transaction_actual_sync
    WHERE transaction_id = NEW.id;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- Rows ready to push to each configured Actual Budget target.
CREATE OR REPLACE VIEW v_actual_pending AS
SELECT
  t.id,
  tgt.id AS target_id,
  tgt.actual_budget_id,
  tgt.actual_account_id AS account,
  t.transaction_date AS date,
  t.amount_minor AS amount,
  t.uid::text AS imported_id,
  coalesce(t.payee, t.description) AS payee_name,
  t.description AS imported_payee,
  t.notes,
  coalesce(NOT t.pending, true) AS cleared
FROM transaction t
JOIN account_actual_target tgt ON tgt.account_id = t.account_id
LEFT JOIN transaction_actual_sync s
  ON s.transaction_id = t.id
 AND s.target_id = tgt.id
WHERE s.transaction_id IS NULL;

-- migrate:down

DROP VIEW IF EXISTS v_actual_pending;

ALTER TABLE account
  ADD COLUMN actual_budget_id text,
  ADD COLUMN actual_account_id text;

COMMENT ON COLUMN account.actual_budget_id IS 'Actual Budget sync ID of the target budget file.';
COMMENT ON COLUMN account.actual_account_id IS 'Actual Budget UUID of the target account.';

ALTER TABLE transaction
  ADD COLUMN actual_synced_at timestamptz;

COMMENT ON COLUMN transaction.actual_synced_at IS 'Timestamp of last push to Actual Budget; NULL means pending sync.';

UPDATE account a
SET actual_budget_id = tgt.actual_budget_id,
    actual_account_id = tgt.actual_account_id
FROM (
  SELECT DISTINCT ON (account_id) account_id, actual_budget_id, actual_account_id
  FROM account_actual_target
  ORDER BY account_id, id
) tgt
WHERE a.id = tgt.account_id;

UPDATE transaction t
SET actual_synced_at = s.synced_at
FROM transaction_actual_sync s
JOIN (
  SELECT DISTINCT ON (account_id) id, account_id
  FROM account_actual_target
  ORDER BY account_id, id
) tgt ON tgt.id = s.target_id
WHERE t.id = s.transaction_id
  AND t.account_id = tgt.account_id;

DROP TABLE IF EXISTS transaction_actual_sync;
DROP TABLE IF EXISTS account_actual_target;

CREATE INDEX tx_actual_pending
  ON transaction (account_id, transaction_date)
  WHERE actual_synced_at IS NULL;

CREATE OR REPLACE FUNCTION tx_mark_dirty()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.amount_minor IS DISTINCT FROM OLD.amount_minor
     OR NEW.pending IS DISTINCT FROM OLD.pending
     OR NEW.description IS DISTINCT FROM OLD.description
     OR NEW.payee IS DISTINCT FROM OLD.payee
     OR NEW.notes IS DISTINCT FROM OLD.notes
     OR NEW.transaction_date IS DISTINCT FROM OLD.transaction_date THEN
    NEW.actual_synced_at := NULL;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE VIEW v_actual_pending AS
SELECT
  t.id,
  a.actual_budget_id,
  a.actual_account_id AS account,
  t.transaction_date AS date,
  t.amount_minor AS amount,
  t.uid::text AS imported_id,
  coalesce(t.payee, t.description) AS payee_name,
  t.description AS imported_payee,
  t.notes,
  coalesce(NOT t.pending, true) AS cleared
FROM transaction t
JOIN account a ON a.id = t.account_id
WHERE t.actual_synced_at IS NULL
  AND a.actual_budget_id IS NOT NULL
  AND a.actual_account_id IS NOT NULL;
