import base64

from patch_job.source import chunk_checksum
from patch_job.validator import missing_columns, validate_row

H = "a" * 64


def row(**kw):
    base = {"pan_enc": b"\x01\x02", "pan_hash": H, "old_exp_date": "1228", "new_exp_date": "1127"}
    base.update(kw)
    return base


def test_valid_row():
    clean, rej = validate_row(row())
    assert rej is None and clean.new_exp_date == "1127"


def test_base64_pan_enc_accepted():
    clean, rej = validate_row(row(pan_enc=base64.b64encode(b"abc").decode()))
    assert rej is None and clean.pan_enc == b"abc"


def test_bad_inputs():
    cases = {
        "PAN_ENC_INVALID": row(pan_enc=None),
        "PAN_HASH_INVALID": row(pan_hash="xyz"),
        "OLD_EXP_INVALID": row(old_exp_date="1328"),
        "NEW_EXP_INVALID": row(new_exp_date="11/27"),
        "EXP_NOT_REDUCED": row(new_exp_date="1229"),
    }
    for code, r in cases.items():
        assert validate_row(r)[1].code == code


def test_equal_exp_rejected_but_flag_can_disable():
    assert validate_row(row(new_exp_date="1228"))[1].code == "EXP_NOT_REDUCED"
    assert validate_row(row(new_exp_date="1229"), require_new_lt_old=False)[1] is None


def test_missing_columns():
    assert missing_columns(["pan_enc", "pan_hash"]) == ["old_exp_date", "new_exp_date"]


def test_checksum_is_stable_and_sensitive():
    a = [row(), row(pan_hash="b" * 64)]
    assert chunk_checksum(a) == chunk_checksum(list(a))
    assert chunk_checksum(a) != chunk_checksum(a[:1])
