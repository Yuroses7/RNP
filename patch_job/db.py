"""Connection to the Huawei Cloud RNP database (PostgreSQL-compatible)."""
from __future__ import annotations

import psycopg2

from .config import Config, get_secret


def connect(cfg: Config):
    conn = psycopg2.connect(
        host=cfg.db_host,
        port=cfg.db_port,
        dbname=cfg.db_name,
        user=cfg.db_user,
        password=get_secret("HW_DB_PASSWORD"),
        sslmode="require",
        connect_timeout=15,
        application_name="patch_exp_job",
        options=f"-c search_path={cfg.db_schema},public -c statement_timeout=0",
    )
    conn.autocommit = False
    return conn
