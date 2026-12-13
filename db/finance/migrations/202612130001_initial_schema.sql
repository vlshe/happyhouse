-- migrate:up

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE bank (
  id   smallserial PRIMARY KEY,
  code text UNIQUE NOT NULL,
  name text NOT NULL
);

CREATE TABLE person (
  id   serial PRIMARY KEY,
  name text UNIQUE NOT NULL
);

CREATE TABLE account (
  id                serial PRIMARY KEY,
  bank_id           smallint NOT NULL REFERENCES bank (id),
  external_id       text,
  iban              text,
  name              text NOT NULL,
  currency          char(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  actual_budget_id  text,
  actual_account_id text,
  UNIQUE (bank_id, external_id),
  UNIQUE (iban)
);

COMMENT ON COLUMN account.external_id IS 'Bank-assigned account ID used for API calls (for example Monobank Account.id).';
COMMENT ON COLUMN account.currency IS 'ISO-4217 3-letter account currency. Determines minor-unit exponent for transaction.amount_minor.';
COMMENT ON COLUMN account.actual_budget_id IS 'Actual Budget sync ID of the target budget file.';
COMMENT ON COLUMN account.actual_account_id IS 'Actual Budget UUID of the target account.';

CREATE TABLE account_owner (
  account_id int NOT NULL REFERENCES account (id) ON DELETE CASCADE,
  person_id  int NOT NULL REFERENCES person (id),
  PRIMARY KEY (account_id, person_id)
);

CREATE TABLE import_source (
  id             bigserial PRIMARY KEY,
  account_id     int REFERENCES account (id),
  kind           text NOT NULL CHECK (kind IN ('api', 'file')),
  location       text,
  content_sha256 bytea,
  period_start   timestamptz,
  period_end     timestamptz,
  imported_at    timestamptz NOT NULL DEFAULT now(),
  CHECK (
    (kind = 'file' AND location IS NOT NULL)
    OR (kind = 'api' AND period_start IS NOT NULL AND period_end IS NOT NULL)
  )
);

COMMENT ON TABLE import_source IS 'Tracks the origin of imported transactions (an API date range or a statement file).';
COMMENT ON COLUMN import_source.location IS 'Google Drive file ID/URL, file path, or API endpoint.';
COMMENT ON COLUMN import_source.content_sha256 IS 'Optional SHA-256 hash of a statement file to prevent duplicate imports.';

CREATE UNIQUE INDEX import_source_sha_uq
  ON import_source (account_id, content_sha256)
  WHERE content_sha256 IS NOT NULL;

CREATE TABLE transaction (
  id                    bigserial PRIMARY KEY,
  uid                   uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  account_id            int NOT NULL REFERENCES account (id),
  person_id             int REFERENCES person (id),
  import_source_id      bigint REFERENCES import_source (id),
  external_id           text,
  transaction_date      date NOT NULL,
  booked_at             timestamptz,
  amount_minor          bigint NOT NULL CHECK (amount_minor <> 0),
  original_amount_minor bigint,
  original_currency     char(3) CHECK (original_currency ~ '^[A-Z]{3}$'),
  description           text NOT NULL,
  payee                 text,
  notes                 text,
  pending               boolean,
  actual_synced_at      timestamptz,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now()
);

COMMENT ON COLUMN transaction.uid IS 'Stable application UUID sent to Actual Budget as imported_id.';
COMMENT ON COLUMN transaction.person_id IS 'Spender when known; leave null when unknown (do not infer from account_owner).';
COMMENT ON COLUMN transaction.external_id IS 'Bank-provided unique transaction ID (for example Monobank Statement.id); used for upsert deduplication.';
COMMENT ON COLUMN transaction.amount_minor IS 'Signed amount in account.currency minor units (kopiykas/cents). Negative is expense.';
COMMENT ON COLUMN transaction.original_amount_minor IS 'Original transaction amount in minor units when original_currency differs from account.currency.';
COMMENT ON COLUMN transaction.pending IS 'True if hold/unsettled, false if cleared, null if unknown.';
COMMENT ON COLUMN transaction.actual_synced_at IS 'Timestamp of last push to Actual Budget; NULL means pending sync.';

CREATE UNIQUE INDEX tx_ext_uq
  ON transaction (account_id, external_id)
  WHERE external_id IS NOT NULL;

CREATE INDEX tx_acct_date
  ON transaction (account_id, transaction_date);

CREATE INDEX tx_actual_pending
  ON transaction (account_id, transaction_date)
  WHERE actual_synced_at IS NULL;

-- Bump updated_at and re-queue for Actual Budget when a material field changes.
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

CREATE TRIGGER trg_tx_mark_dirty
BEFORE UPDATE ON transaction
FOR EACH ROW
EXECUTE FUNCTION tx_mark_dirty();

-- Rows ready to push to Actual Budget.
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

-- migrate:down

DROP VIEW IF EXISTS v_actual_pending;
DROP TRIGGER IF EXISTS trg_tx_mark_dirty ON transaction;
DROP FUNCTION IF EXISTS tx_mark_dirty();
DROP TABLE IF EXISTS transaction;
DROP TABLE IF EXISTS import_source;
DROP TABLE IF EXISTS account_owner;
DROP TABLE IF EXISTS account;
DROP TABLE IF EXISTS person;
DROP TABLE IF EXISTS bank;
