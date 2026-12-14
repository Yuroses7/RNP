"""Cloud Run Job entrypoint.

Exit codes: 0 = success, 1 = failure (Cloud Workflow should retry), 3 = same batch already running.
"""
from __future__ import annotations

import sys

from . import notifier
from .config import Config, get_secret
from .db import connect
from .logging_setup import setup
from .loader import BatchRepo
from .source import BigQuerySource, chunk_checksum
from .validator import validate_row

log = setup()


def run() -> int:
    cfg = Config.from_env()
    log.info("job start", extra={"ctx": {"batch_id": cfg.batch_id, "chunk_size": cfg.chunk_size}})

    conn = connect(cfg)
    repo = BatchRepo(conn)
    summary: dict = {}
    try:
        if not repo.try_lock(cfg.batch_id):
            log.error("batch already running", extra={"ctx": {"batch_id": cfg.batch_id}})
            return 3

        # 6.1 Fetch ---------------------------------------------------------
        src = BigQuerySource(cfg.gcp_project, cfg.source_table)
        src.check_schema()
        total = src.count()
        if total == 0:
            raise RuntimeError("Source has 0 rows - refusing to continue (check Data Platform job)")

        status = repo.start(cfg.batch_id, cfg.run_date, total, cfg.key_version)
        if status == "COMPLETED":
            log.info("batch already completed - nothing to do")
            summary = repo.summary(cfg.batch_id)
            notifier.send(cfg, summary)
            return 0

        # 6.2a Validate + load STG chunk by chunk --------------------------
        received = 0
        loaded = skipped = 0
        for chunk_no, rows in enumerate(src.iter_chunks(cfg.chunk_size), start=1):
            first_row_no = received + 1
            valid, rejected = [], []
            for i, row in enumerate(rows):
                row_no = first_row_no + i
                clean, rej = validate_row(row, cfg.require_new_lt_old)
                if clean:
                    valid.append((row_no, clean))
                else:
                    rejected.append((row_no, row.get("pan_hash"), rej))
            received += len(rows)

            result = repo.load_chunk(
                cfg.batch_id, chunk_no, first_row_no, received, valid, rejected, chunk_checksum(rows)
            )
            loaded += result == "LOADED"
            skipped += result == "SKIPPED"
            log.info(
                "chunk done",
                extra={"ctx": {"chunk_no": chunk_no, "result": result, "valid": len(valid), "rejected": len(rejected)}},
            )

        ok, msg = repo.finish_receive(cfg.batch_id, received)
        if not ok:
            raise RuntimeError(msg)
        log.info("receive complete", extra={"ctx": {"received": received, "loaded": loaded, "skipped": skipped}})

        # 6.2b Invoke stored procedure (decrypt -> patch -> log -> purge) ----
        repo.call_patch_proc(cfg.batch_id, get_secret("PROC_SECRET_KEY"))

        # 6.3 Summary e-mail -----------------------------------------------
        summary = repo.summary(cfg.batch_id)
        notifier.send(cfg, summary)
        return 0 if summary.get("status") == "COMPLETED" else 1

    except Exception as exc:  # noqa: BLE001
        log.exception("job failed")
        try:
            repo.mark_failed(cfg.batch_id, str(exc))
            summary = repo.summary(cfg.batch_id)
        except Exception:  # noqa: BLE001
            log.exception("could not record failure")
        try:
            notifier.send(cfg, summary, fallback_error=str(exc))
        except Exception:  # noqa: BLE001
            log.exception("could not send failure e-mail")
        return 1
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


if __name__ == "__main__":
    sys.exit(run())
