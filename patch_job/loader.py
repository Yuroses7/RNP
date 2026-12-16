"""6.2 Load validated rows into STG on Huawei Cloud: one transaction per chunk, with batch_id."""
import logging
from typing import Iterable
import psycopg2
import psycopg2.extras
from .validator import validate_row

log = logging.getLogger("patch_job.loader")


class LoadError(Exception):
    pass


def batch_state(conn, batch_id):
    with conn.cursor() as cur:
        cur.execute("SELECT status FROM patch_exp.patch_batch WHERE batch_id=%s", (batch_id,))
        row = cur.fetchone()
    return row[0] if row else None


def _reset_partial(conn, batch_id):
    """Batch crashed while RECEIVING: remove everything and reload from scratch."""
    with conn.cursor() as cur:
        for t in ("stg_patch_exp_reject", "stg_patch_exp", "patch_chunk"):
            cur.execute(f"DELETE FROM patch_exp.{t} WHERE batch_id=%s", (batch_id,))
        cur.execute("DELETE FROM patch_exp.patch_batch WHERE batch_id=%s", (batch_id,))
    conn.commit()


def load_batch(conn, batch_id: str, rows: Iterable[dict], chunk_size: int = 2000,
               key_version: str = "V1") -> dict:
    """Returns counters. Raises LoadError if STG does not reconcile with what was sent."""
    status = batch_state(conn, batch_id)
    if status == "RECEIVING":
        log.warning("batch %s was left RECEIVING, reloading", batch_id)
        _reset_partial(conn, batch_id)
    elif status is not None:
        raise LoadError(f"BATCH_EXISTS status={status}")

    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO patch_exp.patch_batch(batch_id,source_run_date,status,key_version) "
            "VALUES (%s,current_date,'RECEIVING',%s)", (batch_id, key_version))
    conn.commit()

    seen_hash, valid, rejected, row_no, chunk_no = set(), 0, 0, 0, 0
    buf, rej = [], []

    def flush_chunk():
        nonlocal buf, rej, chunk_no
        if not buf and not rej:
            return
        with conn.cursor() as cur:
            if buf:
                chunk_no = buf[0][1]
                cur.execute(
                    "INSERT INTO patch_exp.patch_chunk(batch_id,chunk_no,row_count) VALUES (%s,%s,%s) "
                    "ON CONFLICT DO NOTHING", (batch_id, chunk_no, len(buf)))
                psycopg2.extras.execute_values(
                    cur,
                    "INSERT INTO patch_exp.stg_patch_exp(batch_id,chunk_no,row_no,pan_enc,pan_hash,iv,"
                    "old_exp_date,new_exp_date,row_status) VALUES %s",
                    buf, page_size=500)
            if rej:
                psycopg2.extras.execute_values(
                    cur,
                    "INSERT INTO patch_exp.stg_patch_exp_reject(batch_id,pan_hash,reason_code,reason_text) VALUES %s",
                    rej)
        conn.commit()                     # chunk is durable before the next one starts
        buf, rej = [], []

    try:
        for r in rows:
            err = validate_row(r)
            if err is None and r["pan_hash"] in seen_hash:
                err = ("DUPLICATE_PAN", "same card appears more than once in this batch")
            if err:
                rejected += 1
                rej.append((batch_id, (r.get("pan_hash") or "")[:64] or None, err[0], err[1]))
                continue
            seen_hash.add(r["pan_hash"])
            row_no += 1
            chunk_no = (row_no - 1) // chunk_size + 1
            buf.append((batch_id, chunk_no, row_no, psycopg2.Binary(bytes(r["pan_enc"])), r["pan_hash"],
                        psycopg2.Binary(bytes(r["iv"])) if r.get("iv") is not None else None,
                        r["old_exp_date"], r["new_exp_date"], "NEW"))
            valid += 1
            if len(buf) >= chunk_size:
                flush_chunk()
        flush_chunk()
    except Exception:
        conn.rollback()
        with conn.cursor() as cur:
            cur.execute("UPDATE patch_exp.patch_batch SET status='FAILED', error_message='LOAD_INTERRUPTED', "
                        "updated_at=now() WHERE batch_id=%s", (batch_id,))
        conn.commit()
        raise

    # reconcile what is actually in STG against what we sent
    with conn.cursor() as cur:
        cur.execute("SELECT count(*), count(DISTINCT chunk_no) FROM patch_exp.stg_patch_exp WHERE batch_id=%s",
                    (batch_id,))
        in_stg, chunks = cur.fetchone()
        ok = (in_stg == valid)
        cur.execute(
            "UPDATE patch_exp.patch_batch SET status=%s, total_rows_expected=%s, total_chunks_expected=%s, "
            "rows_received=%s, rows_valid=%s, rows_rejected=%s, error_message=%s, updated_at=now() "
            "WHERE batch_id=%s",
            ("RECEIVED" if ok else "FAILED", valid, chunks, in_stg, valid, rejected,
             None if ok else f"RECONCILE_MISMATCH sent={valid} in_stg={in_stg}", batch_id))
    conn.commit()
    if not ok:
        raise LoadError(f"RECONCILE_MISMATCH sent={valid} in_stg={in_stg}")
    return {"valid": valid, "rejected": rejected, "chunks": chunks}
