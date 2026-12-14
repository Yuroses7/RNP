"""Row-level validation. Pure functions, no I/O -> easy to unit test."""
from __future__ import annotations

import base64
import re
from dataclasses import dataclass
from typing import Any, Optional

REQUIRED_COLUMNS = ("pan_enc", "pan_hash", "old_exp_date", "new_exp_date")
OPTIONAL_COLUMNS = ("iv",)

_HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
_EXP_RE = re.compile(r"^(0[1-9]|1[0-2])(\d{2})$")  # MMYY


@dataclass(frozen=True)
class Rejection:
    code: str
    text: str


@dataclass(frozen=True)
class CleanRow:
    pan_enc: bytes
    pan_hash: str
    iv: Optional[bytes]
    old_exp_date: str
    new_exp_date: str


def missing_columns(columns: list[str]) -> list[str]:
    have = {c.lower() for c in columns}
    return [c for c in REQUIRED_COLUMNS if c not in have]


def _to_bytes(v: Any) -> Optional[bytes]:
    if v is None:
        return None
    if isinstance(v, (bytes, bytearray, memoryview)):
        return bytes(v)
    if isinstance(v, str):
        try:
            return base64.b64decode(v, validate=True)
        except Exception:
            return None
    return None


def _ym(mmyy: str) -> int:
    """MMYY -> comparable YYMM integer."""
    return int(mmyy[2:]) * 100 + int(mmyy[:2])


def validate_row(row: dict, require_new_lt_old: bool = True) -> tuple[Optional[CleanRow], Optional[Rejection]]:
    pan_enc = _to_bytes(row.get("pan_enc"))
    if not pan_enc:
        return None, Rejection("PAN_ENC_INVALID", "pan_enc is empty or not valid bytes/base64")

    pan_hash = (row.get("pan_hash") or "").strip()
    if not _HASH_RE.match(pan_hash):
        return None, Rejection("PAN_HASH_INVALID", "pan_hash must be 64 hex chars")

    old_exp = str(row.get("old_exp_date") or "").strip()
    new_exp = str(row.get("new_exp_date") or "").strip()
    if not _EXP_RE.match(old_exp):
        return None, Rejection("OLD_EXP_INVALID", "old_exp_date must be MMYY")
    if not _EXP_RE.match(new_exp):
        return None, Rejection("NEW_EXP_INVALID", "new_exp_date must be MMYY")
    if require_new_lt_old and not _ym(new_exp) < _ym(old_exp):
        return None, Rejection("EXP_NOT_REDUCED", "new_exp_date must be earlier than old_exp_date")

    iv = _to_bytes(row.get("iv")) if row.get("iv") is not None else None
    return CleanRow(pan_enc, pan_hash.lower(), iv, old_exp, new_exp), None
