"""Column-level validation only (the PAN is never decrypted on the GCP side)."""
import re
from typing import Optional

_EXP = re.compile(r"^(0[1-9]|1[0-2])[0-9]{2}$")
_HASH = re.compile(r"^[0-9a-fA-F]{64}$")


def _ym(mmyy: str) -> str:
    return mmyy[2:4] + mmyy[0:2]


def validate_row(r: dict) -> Optional[tuple]:
    """Return None if valid, else (reason_code, reason_text)."""
    pan_enc = r.get("pan_enc")
    if pan_enc is None:
        return ("PAN_ENC_NULL", "pan_enc is null")
    pan_enc = bytes(pan_enc)
    iv = r.get("iv")
    if iv is not None and len(bytes(iv)) != 16:
        return ("IV_LENGTH", "iv must be 16 bytes")
    min_len = 16 if iv is not None else 32          # ciphertext >=16 (+16 IV if embedded)
    if len(pan_enc) < min_len or len(pan_enc) % 16 != 0:
        return ("PAN_ENC_LENGTH", f"unexpected ciphertext length {len(pan_enc)}")
    if not r.get("pan_hash") or not _HASH.match(r["pan_hash"]):
        return ("PAN_HASH_FORMAT", "pan_hash must be 64 hex chars")
    old, new = r.get("old_exp_date"), r.get("new_exp_date")
    if not old or not _EXP.match(old):
        return ("OLD_EXP_FORMAT", "old_exp_date must be MMYY")
    if not new or not _EXP.match(new):
        return ("NEW_EXP_FORMAT", "new_exp_date must be MMYY")
    if _ym(new) >= _ym(old):
        return ("NEW_EXP_NOT_LOWER", "new_exp_date must be earlier than old_exp_date")
    return None
