"""Configuration + secret loading. Secrets come from Secret Manager in Cloud Run,
or from env vars for local development."""
from __future__ import annotations

import os
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone


def get_secret(name: str) -> str:
    project = os.getenv("SECRET_PROJECT")
    if not project:
        value = os.getenv(name)
        if not value:
            raise RuntimeError(f"Secret/env {name} is not set")
        return value
    from google.cloud import secretmanager  # lazy import

    client = secretmanager.SecretManagerServiceClient()
    path = f"projects/{project}/secrets/{name}/versions/latest"
    return client.access_secret_version(name=path).payload.data.decode("utf-8")


def _bool(v: str | None, default: bool) -> bool:
    return default if v is None else v.strip().lower() in ("1", "true", "yes", "y")


def _today_th() -> date:
    return (datetime.now(timezone.utc) + timedelta(hours=7)).date()


@dataclass(frozen=True)
class Config:
    run_date: date
    batch_id: str
    chunk_size: int
    require_new_lt_old: bool
    gcp_project: str
    source_table: str
    key_version: str
    db_host: str
    db_port: int
    db_name: str
    db_user: str
    db_schema: str
    smtp_host: str
    smtp_port: int
    smtp_user: str
    mail_from: str
    mail_to: list[str]

    @staticmethod
    def from_env() -> "Config":
        rd = os.getenv("RUN_DATE")
        run_date = date.fromisoformat(rd) if rd else _today_th()
        return Config(
            run_date=run_date,
            # deterministic: retry / manual re-run ของวันเดียวกัน = batch เดิม (idempotent)
            batch_id=f"patch_exp_{run_date:%Y%m%d}",
            chunk_size=int(os.getenv("CHUNK_SIZE", "2000")),
            require_new_lt_old=_bool(os.getenv("REQUIRE_NEW_LT_OLD"), True),
            gcp_project=os.environ["GCP_PROJECT"],
            source_table=os.environ["SOURCE_TABLE"],
            key_version=os.getenv("KEY_VERSION", "v1"),
            db_host=os.environ["HW_DB_HOST"],
            db_port=int(os.getenv("HW_DB_PORT", "5432")),
            db_name=os.environ["HW_DB_NAME"],
            db_user=os.environ["HW_DB_USER"],
            db_schema=os.getenv("HW_DB_SCHEMA", "patch_exp"),
            smtp_host=os.environ["SMTP_HOST"],
            smtp_port=int(os.getenv("SMTP_PORT", "587")),
            smtp_user=os.getenv("SMTP_USER", ""),
            mail_from=os.environ["MAIL_FROM"],
            mail_to=[m.strip() for m in os.environ["MAIL_TO"].split(",") if m.strip()],
        )
