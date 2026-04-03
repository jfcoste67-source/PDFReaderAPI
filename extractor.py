import re
import pdfplumber
from typing import Optional


def _parse_amount(value: str) -> Optional[float]:
    """Convert a French-formatted number string to float (e.g. '36,50' -> 36.5)."""
    if value is None:
        return None
    return float(value.replace(" ", "").replace(",", "."))


def extract_invoice_data(pdf_path: str) -> dict:
    """Extract key invoice fields from a PDF and return them as a dict."""
    text = ""
    with pdfplumber.open(pdf_path) as pdf:
        for page in pdf.pages:
            page_text = page.extract_text() or ""
            text += page_text + "\n"

    result = {
        "invoice_number": None,
        "invoice_date": None,
        "supplier_name": None,
        "client_name": None,
        "total_ht": None,
        "vat_amount": None,
        "total_ttc": None,
        "currency": "EUR",
        "raw_text": text.strip(),
    }

    # Invoice number and date:  "FACTURE N° 0000138564 du 10/03/2026"
    m = re.search(
        r"FACTURE\s+N[°º]\s*([\w\d]+)\s+du\s+(\d{2}/\d{2}/\d{4})",
        text,
        re.IGNORECASE,
    )
    if m:
        result["invoice_number"] = m.group(1)
        result["invoice_date"] = m.group(2)

    # Supplier: first "SARL / SA / SAS / EURL / SASU" on the page header
    m = re.search(
        r"^((?:SARL|SA|SAS|EURL|SASU|SCOP|SNC)\s+[A-Z0-9 &\-']+)",
        text,
        re.MULTILINE,
    )
    if m:
        result["supplier_name"] = m.group(1).strip()

    # Client block: appears after a blank line following the invoice header
    # Pattern: uppercase multi-word name followed by an address line
    client_match = re.search(
        r"(?:FACTURE[^\n]*\n)(.*?)\n([0-9]+\s+[A-Z][^\n]+)\n(\d{5}\s+[A-Z][^\n]+)",
        text,
        re.DOTALL,
    )
    if client_match:
        result["client_name"] = client_match.group(1).strip()

    # Total HT
    m = re.search(r"Total\s+HT\s+([\d\s]+[,.][\d]{2})", text, re.IGNORECASE)
    if m:
        result["total_ht"] = _parse_amount(m.group(1))

    # TVA amount
    m = re.search(r"\bTVA\b\s+([\d\s]+[,.][\d]{2})", text, re.IGNORECASE)
    if m:
        result["vat_amount"] = _parse_amount(m.group(1))

    # Total TTC
    m = re.search(r"Total\s+TTC\s+([\d\s]+[,.][\d]{2})", text, re.IGNORECASE)
    if m:
        result["total_ttc"] = _parse_amount(m.group(1))

    return result
