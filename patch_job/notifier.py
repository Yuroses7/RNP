"""E-mail summary (step 6.3)."""
from __future__ import annotations

import smtplib
from email.message import EmailMessage

from .config import Config, get_secret

_FIELDS = [
    ("batch_id", "Batch"), ("source_run_date", "Run date"), ("status", "Status"),
    ("total_rows_expected", "Expected rows"), ("rows_received", "Received"),
    ("rows_valid", "Valid"), ("rows_rejected", "Rejected"), ("rows_patched", "Patched"),
    ("rows_skipped", "Skipped"), ("rows_failed", "Failed"), ("chunks_total", "Chunks"),
    ("chunks_failed", "Chunks failed"), ("reconcile_ok", "Reconcile OK"),
    ("retry_count", "Retries"), ("started_at", "Started"), ("finished_at", "Finished"),
    ("error_message", "Error"),
]


def build_message(cfg: Config, summary: dict, fallback_error: str | None = None) -> EmailMessage:
    status = summary.get("status", "FAILED")
    ok = status == "COMPLETED"
    msg = EmailMessage()
    msg["Subject"] = f"[PATCH_EXP][{'OK' if ok else 'ATTENTION'}] {cfg.batch_id} - {status}"
    msg["From"] = cfg.mail_from
    msg["To"] = ", ".join(cfg.mail_to)
    lines = [f"{label:<16}: {summary.get(key)}" for key, label in _FIELDS if summary.get(key) is not None]
    if not summary and fallback_error:
        lines = [f"Batch           : {cfg.batch_id}", f"Error           : {fallback_error}"]
    msg.set_content("\n".join(lines))
    return msg


def send(cfg: Config, summary: dict, fallback_error: str | None = None) -> None:
    msg = build_message(cfg, summary, fallback_error)
    with smtplib.SMTP(cfg.smtp_host, cfg.smtp_port, timeout=30) as s:
        s.starttls()
        if cfg.smtp_user:
            s.login(cfg.smtp_user, get_secret("SMTP_PASSWORD"))
        s.send_message(msg)
