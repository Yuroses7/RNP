from patch_job.validator import validate_row

H = "a" * 64
def row(**kw):
    r = dict(pan_enc=b"x" * 32, iv=b"i" * 16, pan_hash=H, old_exp_date="1230", new_exp_date="0727")
    r.update(kw); return r

def test_valid(): assert validate_row(row()) is None
def test_null_pan(): assert validate_row(row(pan_enc=None))[0] == "PAN_ENC_NULL"
def test_bad_iv(): assert validate_row(row(iv=b"short"))[0] == "IV_LENGTH"
def test_bad_len(): assert validate_row(row(pan_enc=b"x" * 33))[0] == "PAN_ENC_LENGTH"
def test_hash(): assert validate_row(row(pan_hash="zz"))[0] == "PAN_HASH_FORMAT"
def test_month_99(): assert validate_row(row(new_exp_date="9929"))[0] == "NEW_EXP_FORMAT"
def test_old_null(): assert validate_row(row(old_exp_date=None))[0] == "OLD_EXP_FORMAT"
def test_not_lower(): assert validate_row(row(new_exp_date="1230"))[0] == "NEW_EXP_NOT_LOWER"
def test_embedded_iv_needs_32(): assert validate_row(row(iv=None, pan_enc=b"x" * 16))[0] == "PAN_ENC_LENGTH"
