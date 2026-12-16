DO $$
DECLARE
  v_mono_bank_id smallint;
  v_kredo_bank_id smallint;
  v_mono_acct_id int;
  v_kredo_acct_id int;
  v_mono_target_id int;
  v_api_source_id bigint;
  v_file_source_id bigint;
  v_count int;
  v_cleared boolean;
BEGIN
  SELECT id INTO v_mono_bank_id FROM bank WHERE code = 'monobank';
  SELECT id INTO v_kredo_bank_id FROM bank WHERE code = 'kredobank';

  INSERT INTO account (bank_id, external_id, iban, name, currency)
  VALUES (v_mono_bank_id, 'mono-test-1', 'UA000000000000000000000000101', 'Test Mono', 'UAH')
  RETURNING id INTO v_mono_acct_id;

  INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
  VALUES (v_mono_acct_id, '00000000-0000-0000-0000-000000000000', 'actual-account-mono-test')
  RETURNING id INTO v_mono_target_id;

  INSERT INTO account (bank_id, iban, name, currency)
  VALUES (v_kredo_bank_id, 'UA000000000000000000000000102', 'Test Kredo', 'UAH')
  RETURNING id INTO v_kredo_acct_id;

  INSERT INTO account_actual_target (account_id, actual_budget_id, actual_account_id)
  VALUES (v_kredo_acct_id, '00000000-0000-0000-0000-000000000000', 'actual-account-kredo-test');

  INSERT INTO import_source (account_id, kind, period_start, period_end)
  VALUES (v_mono_acct_id, 'api', TIMESTAMPTZ '2026-01-01 00:00:00+02', TIMESTAMPTZ '2026-01-07 00:00:00+02')
  RETURNING id INTO v_api_source_id;

  INSERT INTO import_source (account_id, kind, location, content_sha256, period_start, period_end)
  VALUES (v_kredo_acct_id, 'file', 'gdrive://example-file-id', digest('kredo-xlsx-1', 'sha256'), TIMESTAMPTZ '2026-01-01 00:00:00+02', TIMESTAMPTZ '2026-01-31 23:59:59+02')
  RETURNING id INTO v_file_source_id;

  -- 1. Insert a pending Monobank transaction -> appears in v_actual_pending
  INSERT INTO transaction (account_id, import_source_id, external_id, transaction_date, amount_minor, description, pending)
  VALUES (v_mono_acct_id, v_api_source_id, 'm1', DATE '2026-01-05', -12000, 'Coffee', true);

  SELECT count(*) INTO v_count FROM v_actual_pending;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'Expected 1 pending row, got %', v_count;
  END IF;

  -- 2. Mark synced -> leaves v_actual_pending
  INSERT INTO transaction_actual_sync (transaction_id, target_id, synced_at)
  SELECT id, v_mono_target_id, now() FROM transaction WHERE external_id = 'm1';
  SELECT count(*) INTO v_count FROM v_actual_pending;
  IF v_count <> 0 THEN
    RAISE EXCEPTION 'Expected 0 pending rows after sync, got %', v_count;
  END IF;

  -- 3. Hold settles -> trigger deletes sync rows so it re-appears in v_actual_pending
  UPDATE transaction SET pending = false WHERE external_id = 'm1';
  SELECT cleared INTO v_cleared FROM v_actual_pending WHERE imported_payee = 'Coffee';
  IF v_cleared IS NOT TRUE THEN
    RAISE EXCEPTION 'Expected settled row back in v_actual_pending with cleared=true';
  END IF;

  -- 4. Insert a Kredobank XLSX details row with foreign original_currency (PLN)
  INSERT INTO transaction (
    account_id, import_source_id, transaction_date, booked_at,
    amount_minor, original_amount_minor, original_currency,
    description, payee, pending
  )
  VALUES (
    v_kredo_acct_id, v_file_source_id, DATE '2026-01-06', TIMESTAMPTZ '2026-01-05 14:30:00+02',
    -52000, -4500, 'PLN',
    'EXAMPLE SHOP', 'EXAMPLE', NULL
  );

  SELECT count(*) INTO v_count FROM v_actual_pending;
  IF v_count <> 2 THEN
    RAISE EXCEPTION 'Expected 2 pending rows total, got %', v_count;
  END IF;
END;
$$;
