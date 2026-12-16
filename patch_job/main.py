"""Cloud Run Job entry point.   python -m patch_job.main [batch_id]
Exit code: 0 = COMPLETED, 1 = anything else (so Cloud Workflow can retry / alert)."""
import logging
import re
import sys
from datetime import datetime

import psycopg2
import psycopg2.extras

from . import config, loader, notifier, source

log = logging.getLogger("patch_job")


def summary(conn, batch_id):
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute("SELECT * FROM patch_exp.v_patch_batch_summary WHERE batch_id=%s", (batch_id,))
        return cur.fetchone() or {"batch_id": batch_id, "status": "NOT_FOUND"}


def run(cfg, batch_id) -> int:
    if not re.fullmatch(r"[A-Za-z0-9_\-]{1,40}", batch_id):
        raise ValueError("BATCH_ID_INVALID")
    if not re.fullmatch(r"[0-9a-fA-F]{64}", cfg.secret_key_hex):
        raise ValueError("SECRET_KEY_INVALID: need 64 hex chars")

    load_conn = psycopg2.connect(cfg.loader_dsn)
    try:
        status = loader.batch_state(load_conn, batch_id)
        if status == "COMPLETED":
            log.info("batch %s already COMPLETED, nothing to do", batch_id)
        else:
            if status in (None, "RECEIVING"):
                stats = loader.load_batch(load_conn, batch_id,
                                          source.fetch_rows(cfg.source_dsn, cfg.source_query, cfg.chunk_size),
                                          cfg.chunk_size)
                log.info("loaded %s", stats)
            else:
                log.info("batch %s is %s: skip load, re-run procedure (resume)", batch_id, status)

            # CALL must run outside a transaction block (the procedure COMMITs per chunk)
            run_conn = psycopg2.connect(cfg.runner_dsn)
            run_conn.autocommit = True
            try:
                with run_conn.cursor() as cur:
                    cur.execute("CALL patch_exp.sp_patch_exp_date(%s, %s)", (batch_id, cfg.secret_key_hex))
            finally:
                run_conn.close()

        s = summary(load_conn, batch_id)
        notifier.send(cfg, s)
        return 0 if s["status"] == "COMPLETED" else 1
    finally:
        load_conn.close()


def main(argv=None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    argv = argv if argv is not None else sys.argv[1:]
    batch_id = argv[0] if argv else "patch_exp_" + datetime.now().strftime("%Y%m%d_%H%M")
    try:
        return run(config.load(), batch_id)
    except Exception as e:                       # never print the secret key or PAN
        log.error("JOB_FAILED: %s", str(e).replace(config.os.environ.get("PATCH_SECRET_KEY", "\0"), "***"))
        return 1


if __name__ == "__main__":
    sys.exit(main())
