-- migrate:up

CREATE INDEX tx_acct_booked_at
  ON transaction (account_id, booked_at)
  WHERE booked_at IS NOT NULL;

-- migrate:down

DROP INDEX IF EXISTS tx_acct_booked_at;
