from fastapi import FastAPI, File, UploadFile, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from starlette.middleware.base import BaseHTTPMiddleware
from typing import List
import tempfile
import os
import secrets

from extractor import extract_invoice_data

# Load API key from environment variable set in the systemd unit.
# Generate one with: python3 -c "import secrets; print(secrets.token_hex(32))"
API_KEY = os.environ.get("PDF_API_KEY", "")
if not API_KEY:
    raise RuntimeError("PDF_API_KEY environment variable is not set.")


class ApiKeyMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        if request.url.path in ("/", "/openapi.json", "/docs", "/redoc"):
            return await call_next(request)
        key = request.headers.get("X-API-Key", "")
        if not secrets.compare_digest(key, API_KEY):
            return JSONResponse(status_code=401, content={"detail": "Unauthorized"})
        return await call_next(request)


app = FastAPI(title="Invoice PDF Reader", version="1.0.0")
app.add_middleware(ApiKeyMiddleware)

# CORS: Node app calls internally, but restrict origins if ever exposed via nginx
app.add_middleware(
    CORSMiddleware,
    allow_origins=["http://127.0.0.1:3001", "http://localhost:3001"],
    allow_methods=["POST"],
    allow_headers=["X-API-Key", "Content-Type"],
)

MAX_FILE_SIZE = 10 * 1024 * 1024  # 10 MB


async def _process_upload(file: UploadFile) -> dict:
    """Read, validate, and extract data from a single uploaded PDF."""
    if not file.filename.lower().endswith(".pdf"):
        return {"filename": file.filename, "error": "Not a PDF file"}

    contents = await file.read()
    if len(contents) > MAX_FILE_SIZE:
        return {"filename": file.filename, "error": "File too large (max 10 MB)"}

    with tempfile.NamedTemporaryFile(delete=False, suffix=".pdf") as tmp:
        tmp.write(contents)
        tmp_path = tmp.name

    try:
        data = extract_invoice_data(tmp_path)
        data["filename"] = file.filename
        return data
    except Exception as exc:
        return {"filename": file.filename, "error": str(exc)}
    finally:
        os.unlink(tmp_path)


@app.post("/extract", summary="Extract data from a single invoice PDF")
async def extract(file: UploadFile = File(...)):
    result = await _process_upload(file)
    if "error" in result:
        raise HTTPException(status_code=400, detail=result["error"])
    return result


@app.post(
    "/extract/batch",
    summary="Extract data from multiple invoice PDFs — returns a downloadable JSON file",
)
async def extract_batch(files: List[UploadFile] = File(...)):
    if not files:
        raise HTTPException(status_code=400, detail="No files provided.")
    if len(files) > 50:
        raise HTTPException(status_code=400, detail="Maximum 50 files per request.")

    results = []
    for file in files:
        result = await _process_upload(file)
        results.append(result)

    payload = {"count": len(results), "invoices": results}

    return JSONResponse(
        content=payload,
        headers={"Content-Disposition": "attachment; filename=invoices.json"},
    )
