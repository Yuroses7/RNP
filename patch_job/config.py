"""Settings come from environment variables (Cloud Run: Secret Manager -> env)."""
import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Config:
    loader_dsn: str       # role svc_patch_loader : load STG, read summary
    runner_dsn: str       # role svc_patch_runner : CALL sp_patch_exp_date
    source_dsn: str       # Data Platform dataview (encrypted rows)
    source_query: str
    secret_key_hex: str   # AES-256 key, 64 hex chars (Secret Manager)
    chunk_size: int = 2000
    smtp_host: str = ""
    smtp_port: int = 25
    mail_from: str = ""
    mail_to: str = ""


def load() -> Config:
    def req(name):
        v = os.environ.get(name)
        if not v:
            raise RuntimeError(f"CONFIG_MISSING: {name}")
        return v

    return Config(
        loader_dsn=req("LOADER_DSN"),
        runner_dsn=req("RUNNER_DSN"),
        source_dsn=req("SOURCE_DSN"),
        source_query=os.environ.get(
            "SOURCE_QUERY",
            "SELECT pan_enc, iv, pan_hash, old_exp_date, new_exp_date "
            "FROM mock_source.mock_dataview_enc ORDER BY record_id"),
        secret_key_hex=req("PATCH_SECRET_KEY"),
        chunk_size=int(os.environ.get("CHUNK_SIZE", "2000")),
        smtp_host=os.environ.get("SMTP_HOST", ""),
        smtp_port=int(os.environ.get("SMTP_PORT", "25")),
        mail_from=os.environ.get("MAIL_FROM", ""),
        mail_to=os.environ.get("MAIL_TO", ""),
    )
