"""6.3 Summary e-mail. Without SMTP_HOST the text is just logged (demo / local)."""
import logging
import smtplib
from email.message import EmailMessage

log = logging.getLogger("patch_job.notifier")


def build_summary(s: dict) -> tuple:
    subject = f"[Patch EXP] {s['batch_id']} : {s['status']}"
    lines = [f"{k:22}: {s[k]}" for k in (
        "batch_id", "status", "total_rows_expected", "rows_received", "rows_valid", "rows_rejected",
        "rows_patched", "rows_skipped", "rows_failed", "chunks_total", "chunks_failed",
        "reconcile_ok", "started_at", "finished_at", "error_message") if k in s]
    return subject, "\n".join(lines)


def send(cfg, summary: dict) -> None:
    subject, body = build_summary(summary)
    if not cfg.smtp_host:
        log.info("E-mail (not sent, SMTP_HOST empty)\n%s\n%s", subject, body)
        return
    msg = EmailMessage()
    msg["Subject"], msg["From"], msg["To"] = subject, cfg.mail_from, cfg.mail_to
    msg.set_content(body)
    with smtplib.SMTP(cfg.smtp_host, cfg.smtp_port, timeout=30) as smtp:
        smtp.send_message(msg)
