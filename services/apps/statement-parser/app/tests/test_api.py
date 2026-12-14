from datetime import date
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from unittest.mock import Mock

import pytest
from fastapi.testclient import TestClient
from kredobank_parser import Statement, StatementSummary, Transaction
from openpyxl import Workbook

from app import kredobank
from app.main import app


PARSE_URL = "/v1/kredobank/parse"
SYNTHETIC_IBAN = "UA" + "0" * 27


@pytest.fixture
def client():
    with TestClient(app) as test_client:
        yield test_client


def card_details(currency, amount, stamp="01102025 101500"):
    return (
        f"Сума {amount} {currency} Дата.{stamp}, "
        "Код DEMO TERM\\DEMO ACQUIRER\\DEMO SHOP\\REF, № 0000 **** 0000"
    )


def build_xlsx(*rows, closing_balance=94.5):
    workbook = Workbook()
    sheet = workbook.active
    sheet.append(("Рахунок", SYNTHETIC_IBAN))
    sheet.append(("Валюта рахунку", "UAH"))
    sheet.append(("Період", "з 01.01.2025 по 31.01.2025"))
    sheet.append(("Баланс на початок періоду", 100))
    sheet.append(("Баланс на кінець періоду", closing_balance))
    sheet.append(("Кредитний ліміт", 0))
    sheet.append(("Заборгованість", 0))
    sheet.append(("Сума витрат за період", -sum(row[3] for row in rows if row[3] < 0)))
    sheet.append(
        ("Сума зарахувань за період", sum(row[3] for row in rows if row[3] > 0))
    )
    sheet.append(
        ("Дата", "Номер документа", "Деталі операції", "Сума у валюті рахунку")
    )
    for row in rows:
        sheet.append(row)
    with BytesIO() as buffer:
        workbook.save(buffer)
        workbook.close()
        return buffer.getvalue()


def test_healthz(client):
    response = client.get("/healthz")

    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_parse_synthetic_xlsx(client):
    foreign_debit = card_details("EUR", "1.23")
    same_currency = card_details("UAH", "1.00")
    foreign_credit = card_details("EUR", "0.87")
    body = build_xlsx(
        ("12.01.2025", "DEMO-1", foreign_debit, -5),
        ("13.01.2025", "DEMO-2", same_currency, 1),
        ("14.01.2025", "DEMO-3", None, -2.5),
        ("15.01.2025", "DEMO-4", foreign_credit, 1),
    )

    response = client.post(
        f"{PARSE_URL}?format=xlsx",
        content=body,
        headers={"Content-Type": "application/octet-stream"},
    )

    assert response.status_code == 200
    assert response.json() == {
        "content_sha256": sha256(body).hexdigest(),
        "summary": {
            "account_iban": SYNTHETIC_IBAN,
            "currency": "UAH",
            "period_start": "2025-01-01",
            "period_end": "2025-01-31",
            "opening_balance": 10000,
            "closing_balance": 9450,
        },
        "transactions": [
            {
                "external_id": "2025-01-12:DEMO-1",
                "transaction_date": "2025-01-10",
                "booked_at": "2025-01-10T10:15:00+02:00",
                "amount_minor": -500,
                "original_amount_minor": -123,
                "original_currency": "EUR",
                "description": foreign_debit,
                "payee": "DEMO SHOP",
            },
            {
                "external_id": "2025-01-13:DEMO-2",
                "transaction_date": "2025-01-10",
                "booked_at": "2025-01-10T10:15:00+02:00",
                "amount_minor": 100,
                "original_amount_minor": None,
                "original_currency": None,
                "description": same_currency,
                "payee": "DEMO SHOP",
            },
            {
                "external_id": "2025-01-14:DEMO-3",
                "transaction_date": "2025-01-14",
                "booked_at": None,
                "amount_minor": -250,
                "original_amount_minor": None,
                "original_currency": None,
                "description": "Kredobank",
                "payee": None,
            },
            {
                "external_id": "2025-01-15:DEMO-4",
                "transaction_date": "2025-01-10",
                "booked_at": "2025-01-10T10:15:00+02:00",
                "amount_minor": 100,
                "original_amount_minor": 87,
                "original_currency": "EUR",
                "description": foreign_credit,
                "payee": "DEMO SHOP",
            },
        ],
    }


def test_pdf_normalizes_blank_document_numbers(client, monkeypatch):
    body = b"%PDF synthetic statement"
    parsed_files = []
    day = date(2025, 1, 1)
    row = Transaction(
        date=day, posted_date=day, doc_number="", details=" ", amount=-500
    )
    summary = StatementSummary(
        account_iban=f" ua {SYNTHETIC_IBAN[2:]} ",
        currency="UAH",
        period_start=day,
        period_end=day,
        generated_at=None,
        opening_balance=10000,
        closing_balance=9000,
        credit_limit=0,
        debt=0,
        total_expenses=1000,
        total_income=0,
    )

    def parse_statement(path, *, mode):
        path = Path(path)
        assert path.suffix == ".pdf"
        assert path.parent == Path("/tmp")
        assert path.read_bytes() == body
        assert mode == "details"
        parsed_files.append(path)
        return Statement((row, row), summary)

    monkeypatch.setattr(kredobank, "parse_statement", parse_statement)

    response = client.post(f"{PARSE_URL}?format=pdf", content=body)

    assert response.status_code == 200
    result = response.json()
    assert result["summary"]["account_iban"] == SYNTHETIC_IBAN
    assert [row["external_id"] for row in result["transactions"]] == [None, None]
    assert all(row["description"] == "Kredobank" for row in result["transactions"])
    assert len(parsed_files) == 1
    assert not parsed_files[0].exists()


@pytest.mark.parametrize(
    ("format", "body"),
    [
        ("xlsx", b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1legacy"),
        ("xlsx", b"%PDF other format"),
        ("pdf", b"PK other format"),
        ("pdf", b""),
    ],
)
def test_rejects_bad_magic(client, format, body):
    response = client.post(PARSE_URL, params={"format": format}, content=body)

    assert response.status_code == 422
    assert response.json() == {"error": "invalid_magic_bytes"}


@pytest.mark.parametrize("params", [{"format": "csv"}, {"format": "xls"}, {}])
def test_rejects_unsupported_format(client, params):
    response = client.post(PARSE_URL, params=params, content=b"PK")

    assert response.status_code == 422
    assert response.json() == {"error": "unsupported_format"}


def test_rejects_missing_summary_before_checking_balance(client, monkeypatch):
    statement = Mock(summary=None)
    statement.is_balanced.side_effect = AssertionError(
        "Balance check ran without a summary"
    )
    monkeypatch.setattr(kredobank, "parse_statement", lambda path, **kwargs: statement)

    response = client.post(f"{PARSE_URL}?format=xlsx", content=b"PK")

    assert response.status_code == 422
    assert response.json() == {"error": "missing_summary"}


@pytest.mark.parametrize(
    ("rows", "closing_balance", "error"),
    [
        ([("12.01.2025", "DEMO-1", "DEMO", -5)], 96, "unbalanced_statement"),
        ([("12.01.2025", "DEMO-1", "DEMO", 0)], 100, "zero_amount_transaction"),
        ([("12.01.2025", "DEMO-1", "DEMO", -5)] * 2, 90, "duplicate_external_id"),
    ],
)
def test_rejects_invalid_statements(client, rows, closing_balance, error):
    body = build_xlsx(*rows, closing_balance=closing_balance)

    response = client.post(f"{PARSE_URL}?format=xlsx", content=body)

    assert response.status_code == 422
    assert response.json() == {"error": error}


@pytest.mark.parametrize(
    "exception_type", [ValueError, TypeError, OSError, RuntimeError]
)
def test_parser_errors_do_not_expose_statement_data(
    client, monkeypatch, caplog, exception_type
):
    parsed_files = []
    sensitive_detail = f"synthetic private data {SYNTHETIC_IBAN}"

    def fail_parsing(path, *, mode):
        parsed_files.append(Path(path))
        raise exception_type(sensitive_detail)

    monkeypatch.setattr(kredobank, "parse_statement", fail_parsing)

    response = client.post(f"{PARSE_URL}?format=xlsx", content=b"PK")

    assert response.status_code == 422
    assert response.json() == {
        "error": "parse_error",
        "detail": "Unable to parse the statement.",
    }
    assert sensitive_detail not in caplog.text
    assert len(parsed_files) == 1
    assert not parsed_files[0].exists()


def test_suppresses_upstream_document_number_logs(client, caplog):
    details = card_details("EUR", "1.23", stamp="02012025 101500")
    body = build_xlsx(
        ("12.01.2025", "PRIVATE-DEMO-DOC", details, -5), closing_balance=95
    )

    response = client.post(f"{PARSE_URL}?format=xlsx", content=body)

    assert response.status_code == 200
    assert response.json()["transactions"][0]["booked_at"] is None
    assert "PRIVATE-DEMO-DOC" not in caplog.text


def test_malformed_pdf_does_not_log_parser_diagnostics(client, capfd):
    response = client.post(f"{PARSE_URL}?format=pdf", content=b"%PDF-1.7\ninvalid\n")

    assert response.status_code == 422
    assert response.json()["error"] == "parse_error"
    assert capfd.readouterr() == ("", "")


def test_rejects_oversized_payload_without_content_length(client):
    def body():
        yield b"PK"
        for _ in range(10):
            yield b"\0" * (1024 * 1024)

    response = client.post(f"{PARSE_URL}?format=xlsx", content=body())

    assert response.status_code == 413
    assert response.json() == {"error": "payload_too_large"}
