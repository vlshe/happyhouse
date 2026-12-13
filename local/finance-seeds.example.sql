-- Copy to local/finance-seeds.sql (gitignored) and replace placeholders with real values.

INSERT INTO person (name)
VALUES ('Alice'), ('Bob')
ON CONFLICT (name) DO NOTHING;

INSERT INTO account (bank_id, external_id, iban, name, currency, actual_budget_id, actual_account_id)
SELECT b.id, 'mono-account-id-example', 'UA000000000000000000000000001', 'Mono Black UAH', 'UAH', '00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000001'
FROM bank b
WHERE b.code = 'monobank'
ON CONFLICT DO NOTHING;

INSERT INTO account (bank_id, external_id, iban, name, currency, actual_budget_id, actual_account_id)
SELECT b.id, NULL, 'UA000000000000000000000000002', 'Kredobank UAH', 'UAH', '00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000002'
FROM bank b
WHERE b.code = 'kredobank'
ON CONFLICT DO NOTHING;

INSERT INTO account_owner (account_id, person_id)
SELECT a.id, p.id
FROM account a
JOIN person p ON p.name = 'Alice'
WHERE a.iban IN ('UA000000000000000000000000001', 'UA000000000000000000000000002')
ON CONFLICT DO NOTHING;
