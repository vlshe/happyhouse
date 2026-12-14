import logging
from hashlib import sha256
from pathlib import Path
from tempfile import NamedTemporaryFile

import pymupdf
from kredobank_parser import parse_statement

# Upstream diagnostics can include document numbers or parts of an input file.
logging.getLogger("kredobank_parser").setLevel(logging.CRITICAL + 1)
pymupdf.TOOLS.mupdf_display_errors(False)
pymupdf.TOOLS.mupdf_display_warnings(False)


class StatementError(Exception):
    def __init__(self, code: str, detail: str | None = None) -> None:
        super().__init__(code)
        self.code = code
        self.detail = detail


def parse_kredobank(body: bytearray, file_format: str) -> dict[str, object]:
    content_sha256 = sha256(body).hexdigest()
    upload = NamedTemporaryFile(dir="/tmp", suffix=f".{file_format}", delete=False)
    try:
        with upload:
            upload.write(body)
        try:
            statement = parse_statement(upload.name, mode="details")
        except (ValueError, TypeError, OSError, RuntimeError):
            raise StatementError(
                "parse_error", "Unable to parse the statement."
            ) from None
        except Exception:
            raise RuntimeError("Unexpected statement parser failure.") from None
    finally:
        Path(upload.name).unlink(missing_ok=True)

    summary = statement.summary
    if summary is None:
        raise StatementError("missing_summary")
    if not statement.is_balanced():
        raise StatementError("unbalanced_statement")

    transactions = []
    external_ids: set[str] = set()
    for tx in statement.transactions:
        if tx.amount == 0:
            raise StatementError("zero_amount_transaction")

        external_id = None
        if tx.doc_number and tx.posted_date is not None:
            external_id = f"{tx.posted_date.isoformat()}:{tx.doc_number}"
            if external_id in external_ids:
                raise StatementError("duplicate_external_id")
            external_ids.add(external_id)

        original_currency = tx.original_currency
        original_amount = None
        if not original_currency or original_currency == summary.currency:
            original_currency = None
        elif tx.original_amount is not None:
            original_amount = abs(tx.original_amount) * (-1 if tx.amount < 0 else 1)

        transactions.append(
            {
                "external_id": external_id,
                "transaction_date": tx.date.isoformat(),
                "booked_at": tx.operation_at.isoformat() if tx.operation_at else None,
                "amount_minor": tx.amount,
                "original_amount_minor": original_amount,
                "original_currency": original_currency,
                "description": tx.details if tx.details.strip() else "Kredobank",
                "payee": tx.merchant or None,
            }
        )

    return {
        "content_sha256": content_sha256,
        "summary": {
            "account_iban": "".join(summary.account_iban.split()).upper(),
            "currency": summary.currency,
            "period_start": summary.period_start.isoformat(),
            "period_end": summary.period_end.isoformat(),
            "opening_balance": summary.opening_balance,
            "closing_balance": summary.closing_balance,
        },
        "transactions": transactions,
    }
