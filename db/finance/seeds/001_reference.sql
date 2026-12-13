INSERT INTO bank (code, name)
VALUES
  ('monobank', 'Monobank'),
  ('kredobank', 'Kredobank')
ON CONFLICT (code) DO NOTHING;
