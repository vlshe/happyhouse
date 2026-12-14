from anyio import CapacityLimiter, to_thread
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from app.kredobank import StatementError, parse_kredobank

MAX_PAYLOAD_BYTES = 10 * 1024 * 1024
MAGIC_BYTES = {"xlsx": b"PK", "pdf": b"%PDF"}

app = FastAPI()
# Do not run PDF parser calls concurrently in one process.
parse_limiter = CapacityLimiter(1)


@app.get("/healthz")
async def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/kredobank/parse")
async def parse(request: Request, format: str = "") -> JSONResponse:
    magic = MAGIC_BYTES.get(format)
    if magic is None:
        return JSONResponse({"error": "unsupported_format"}, status_code=422)

    body = bytearray()
    async for chunk in request.stream():
        if len(body) + len(chunk) > MAX_PAYLOAD_BYTES:
            return JSONResponse({"error": "payload_too_large"}, status_code=413)
        body.extend(chunk)

    if not body.startswith(magic):
        return JSONResponse({"error": "invalid_magic_bytes"}, status_code=422)

    try:
        result = await to_thread.run_sync(
            parse_kredobank, body, format, limiter=parse_limiter
        )
    except StatementError as exc:
        error = {"error": exc.code}
        if exc.detail is not None:
            error["detail"] = exc.detail
        return JSONResponse(error, status_code=422)

    return JSONResponse(result)
