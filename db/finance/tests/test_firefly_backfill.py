import importlib.util
import os
import pathlib
import unittest
from unittest import mock


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[3] / "scripts" / "firefly-backfill.py"


def load_module():
    spec = importlib.util.spec_from_file_location("firefly_backfill", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class BackfillPayloadTest(unittest.TestCase):
    def test_has_db_config_accepts_url_or_pg_environment(self):
        mod = load_module()
        self.assertTrue(mod.has_db_config("postgresql://example"))
        with mock.patch.dict(os.environ, {"PGHOST": "db", "PGDATABASE": "finance", "PGUSER": "finance"}, clear=True):
            self.assertTrue(mod.has_db_config(None))
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertFalse(mod.has_db_config(None))

    def test_withdrawal_payload_uses_exact_decimals_and_source_id(self):
        mod = load_module()
        payload, reason = mod.build_payload({
            "amount_minor": -4550,
            "currency": "UAH",
            "transaction_date": "2026-01-15",
            "description": "Groceries",
            "payee": "Market",
            "remote_account_id": "42",
            "stable_key": "uid-1:2",
        })
        self.assertIsNone(reason)
        self.assertEqual(payload, {
            "transactions": [{
                "type": "withdrawal",
                "date": "2026-01-15",
                "amount": "45.50",
                "description": "Groceries",
                "currency_code": "UAH",
                "external_id": "uid-1:2",
                "source_id": "42",
                "destination_name": "Market",
            }],
            "apply_rules": False,
            "fire_webhooks": False,
        })

    def test_deposit_payload_handles_zero_and_three_decimal_currencies(self):
        mod = load_module()
        jpy, reason = mod.build_payload({
            "amount_minor": 1500,
            "currency": "JPY",
            "transaction_date": "2026-01-16",
            "description": "Refund",
            "payee": None,
            "remote_account_id": "7",
            "stable_key": "uid-2:3",
        })
        self.assertIsNone(reason)
        self.assertEqual(jpy["transactions"][0]["amount"], "1500")
        self.assertEqual(jpy["transactions"][0]["destination_id"], "7")
        self.assertEqual(jpy["transactions"][0]["source_name"], "Refund")

        kwd, reason = mod.build_payload({
            "amount_minor": 5,
            "currency": "KWD",
            "transaction_date": "2026-01-16",
            "description": "Small",
            "payee": "Shop",
            "remote_account_id": "7",
            "stable_key": "uid-3:3",
        })
        self.assertIsNone(reason)
        self.assertEqual(kwd["transactions"][0]["amount"], "0.005")

    def test_invalid_rows_return_review_reasons(self):
        mod = load_module()
        base = {
            "amount_minor": -100,
            "currency": "UAH",
            "transaction_date": "2026-01-15",
            "description": "Test",
            "payee": "Shop",
            "remote_account_id": "1",
            "stable_key": "uid:1",
        }
        self.assertEqual(mod.build_payload({**base, "currency": "XXX"})[1], "unsupported_currency")
        self.assertEqual(mod.build_payload({**base, "amount_minor": 0})[1], "zero_amount")
        self.assertEqual(mod.build_payload({**base, "description": "", "payee": None})[1], "missing_description")

    def test_search_classification_and_create_response_parsing(self):
        mod = load_module()
        self.assertEqual(mod.classify_search(200, {"data": [], "meta": {"pagination": {"total": 0}}}), ("create", None, None))
        self.assertEqual(
            mod.classify_search(200, {
                "data": [{"id": "10", "attributes": {"transactions": [{"transaction_journal_id": "20"}]}}],
                "meta": {"pagination": {"total": 1}},
            }),
            ("existing", "10", "20"),
        )
        self.assertEqual(mod.classify_search(200, {"data": [], "meta": {"pagination": {"total": 2}}}), ("ambiguous", None, None))
        self.assertEqual(mod.classify_search(200, {"data": []}), ("retry", None, None))
        self.assertEqual(mod.classify_search(503, {"data": [], "meta": {"pagination": {"total": 0}}}), ("retry", None, None))

        self.assertEqual(
            mod.parse_create_response(200, {"data": {"id": "11", "attributes": {"transactions": [{"transaction_journal_id": "21"}]}}}),
            ("11", "21"),
        )
        self.assertEqual(mod.parse_create_response(422, {"message": "invalid"}), (None, None))


if __name__ == "__main__":
    unittest.main()
