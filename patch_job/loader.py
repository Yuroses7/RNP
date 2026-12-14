"""Loads validated chunks into STG with per-chunk atomic transactions and status tracking."""
from __future__ import annotations

import logging
from typing import Optional

from psycopg2.extras import execute_values

from .validator import CleanRow, Rejection

log = logging.getLogger("patch_job")


class BatchRepo:
    def __init__(self, conn):
        self.conn = conn

    # ---- concurrency guard -------------------------------------------------
    def try_lock(self, batch_id: str) -> bool:
        with self.conn.cursor() as cur:
            cur.execute("SELECT pg_try_advisory_lock(hashtext(%s))", (batch_id,))
            return bool(cur.fetchone()[0])

    # ---- batch header ------------------------------------------------------
    def start(self, batch_id: str, run_date, total_expected: int, key_version: str) -> str:
        """Create batch if new, else mark a retry. Returns current status."""
        with self.conn.cursor() as cur:
            cur.execute(
                """INSERT INTO patch_batch (batch_id, source_run_date, total_rows_expected, key_version)
                   VALUES (%s, %s, %s, %s) ON CONFLICT (batch_id) DO NOTHING""",
                (batch_id, run_date, total_expected, key_version),
            )
            cur.execute("SELECT status FROM patch_batch WHERE batch_id=%s FOR UPDATE", (batch_id,))
            status = cur.fetchone()[0]
            if status in ("FAILED", "PARTIAL", "RECEIVING"):
                cur.execute(
                    """UPDATE patch_batch
                          SET status='RECEIVING', total_rows_expected=%s, key_version=%s,
                              retry_count = retry_count + CASE WHEN status='RECEIVING' THEN 0 ELSE 1 END,
                              error_message=NULL, finished_at=NULL, updated_at=now()
                        WHERE batch_id=%s""",
                    (total_expected, key_version, batch_id),
                )
                status = "RECEIVING"
        self.conn.commit()
        return status

    def finish_receive(self, batch_id: str, received: int) -> tuple[bool, str]:
        """Recount from DB (source of truth) and reconcile against expected."""
        with self.conn.cursor() as cur:
            cur.execute("SELECT count(*) FROM stg_patch_exp WHERE batch_id=%s", (batch_id,))
            valid = cur.fetchone()[0]
            cur.execute("SELECT count(*) FROM stg_patch_exp_reject WHERE batch_id=%s", (batch_id,))
            rejected = cur.fetchone()[0]
            cur.execute("SELECT total_rows_expected FROM patch_batch WHERE batch_id=%s", (batch_id,))
            expected = cur.fetchone()[0]
            ok = received == expected and valid + rejected == expected
            msg = "" if ok else (
                f"Reconcile mismatch: expected={expected} received={received} valid={valid} rejected={rejected}"
            )
            cur.execute(
                """UPDATE patch_batch
                      SET rows_received=%s, rows_valid=%s, rows_rejected=%s,
                          status=%s, error_message=NULLIF(%s,''), updated_at=now()
                    WHERE batch_id=%s""",
                (received, valid, rejected, "RECEIVED" if ok else "FAILED", msg, batch_id),
            )
        self.conn.commit()
        return ok, msg

    def mark_failed(self, batch_id: str, message: str) -> None:
        self.conn.rollback()
        with self.conn.cursor() as cur:
            cur.execute(
                """UPDATE patch_batch SET status='FAILED', error_message=%s,
                          finished_at=now(), updated_at=now()
                    WHERE batch_id=%s AND status <> 'COMPLETED'""",
                (message[:2000], batch_id),
            )
        self.conn.commit()

    # ---- chunk load --------------------------------------------------------
    def load_chunk(
        self,
        batch_id: str,
        chunk_no: int,
        first_row_no: int,
        last_row_no: int,
        valid: list[tuple[int, CleanRow]],
        rejected: list[tuple[int, Optional[str], Rejection]],
        checksum: str,
    ) -> str:
        """One atomic transaction per chunk. Returns 'SKIPPED' or 'LOADED'."""
        with self.conn.cursor() as cur:
            cur.execute(
                "SELECT status, chunk_checksum FROM patch_chunk WHERE batch_id=%s AND chunk_no=%s",
                (batch_id, chunk_no),
            )
            existing = cur.fetchone()
            if existing and existing[1] == checksum and existing[0] != "FAILED":
                self.conn.commit()
                return "SKIPPED"  # โหลดแล้ว/ประมวลผลต่อไปแล้ว ไม่ต้องทำซ้ำ

            cur.execute(
                """INSERT INTO patch_chunk (batch_id, chunk_no, row_count, chunk_checksum, status)
                   VALUES (%s,%s,%s,%s,'LOADED')
                   ON CONFLICT (batch_id, chunk_no) DO UPDATE
                     SET row_count=EXCLUDED.row_count, chunk_checksum=EXCLUDED.chunk_checksum,
                         status='LOADED', attempt=patch_chunk.attempt+1,
                         error_message=NULL, updated_at=now()""",
                (batch_id, chunk_no, len(valid), checksum),
            )
            # ล้างของเก่าใน chunk นี้ก่อน (กรณี reload) แล้วใส่ใหม่ ภายใน txn เดียว
            cur.execute("DELETE FROM stg_patch_exp WHERE batch_id=%s AND chunk_no=%s", (batch_id, chunk_no))
            cur.execute(
                "DELETE FROM stg_patch_exp_reject WHERE batch_id=%s AND row_no BETWEEN %s AND %s",
                (batch_id, first_row_no, last_row_no),
            )
            if valid:
                execute_values(
                    cur,
                    """INSERT INTO stg_patch_exp
                       (batch_id, chunk_no, row_no, pan_enc, pan_hash, iv, old_exp_date, new_exp_date, row_status)
                       VALUES %s""",
                    [
                        (batch_id, chunk_no, rn, r.pan_enc, r.pan_hash, r.iv, r.old_exp_date, r.new_exp_date, "VALID")
                        for rn, r in valid
                    ],
                    page_size=1000,
                )
            if rejected:
                execute_values(
                    cur,
                    """INSERT INTO stg_patch_exp_reject (batch_id, row_no, pan_hash, reason_code, reason_text)
                       VALUES %s""",
                    [(batch_id, rn, ph, rej.code, rej.text) for rn, ph, rej in rejected],
                )
        self.conn.commit()
        return "LOADED"

    # ---- stored procedure + summary ---------------------------------------
    def call_patch_proc(self, batch_id: str, secret_key: str) -> None:
        with self.conn.cursor() as cur:
            cur.execute("CALL sp_patch_exp_date(%s, %s)", (batch_id, secret_key))
        self.conn.commit()
        self.conn.commit()
        self.conn.autocommit = True          # ให้ proc COMMIT เองทีละ chunk ได้
        try:
            with self.conn.cursor() as cur:
                cur.execute("CALL sp_patch_exp_date(%s, %s)", (batch_id, secret_key))
        finally:
           self.conn.autocommit = False

    def summary(self, batch_id: str) -> dict:
        with self.conn.cursor() as cur:
            cur.execute("SELECT * FROM v_patch_batch_summary WHERE batch_id=%s", (batch_id,))
            cols = [d[0] for d in cur.description]
            row = cur.fetchone()
        self.conn.commit()
        return dict(zip(cols, row)) if row else {}
