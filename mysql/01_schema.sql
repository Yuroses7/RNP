-- =====================================================================
-- 01_schema.sql  (MySQL 8.0+)
-- Flow: STG(encrypted) -> sp_patch_exp_date -> DEC(decrypted) -> vcactx -> LOG
-- =====================================================================
USE patch_exp;

CREATE TABLE IF NOT EXISTS patch_batch (
    batch_id              VARCHAR(40)  NOT NULL PRIMARY KEY,
    source_run_date       DATE         NOT NULL,
    status                VARCHAR(20)  NOT NULL DEFAULT 'RECEIVING',
    total_rows_expected   INT NULL,
    total_chunks_expected INT NULL,
    rows_received         INT NOT NULL DEFAULT 0,
    rows_valid            INT NOT NULL DEFAULT 0,
    rows_rejected         INT NOT NULL DEFAULT 0,
    rows_patched          INT NOT NULL DEFAULT 0,
    rows_skipped          INT NOT NULL DEFAULT 0,
    rows_failed           INT NOT NULL DEFAULT 0,
    retry_count           INT NOT NULL DEFAULT 0,
    key_version           VARCHAR(20) NULL,
    source_checksum       VARCHAR(64) NULL,
    error_message         VARCHAR(2000) NULL,
    started_at            DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    finished_at           DATETIME NULL,
    updated_at            DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT ck_batch_status CHECK (status IN
      ('RECEIVING','RECEIVED','DECRYPTING','DECRYPTED','PATCHING',
       'COMPLETED','PARTIAL','FAILED','CANCELLED'))
);

CREATE TABLE IF NOT EXISTS patch_chunk (
    batch_id       VARCHAR(40) NOT NULL,
    chunk_no       INT NOT NULL,
    row_count      INT NOT NULL,
    chunk_checksum VARCHAR(64) NULL,
    status         VARCHAR(20) NOT NULL DEFAULT 'LOADED',   -- LOADED/DECRYPTED/PATCHED/FAILED
    attempt        INT NOT NULL DEFAULT 1,
    error_message  VARCHAR(2000) NULL,
    created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (batch_id, chunk_no),
    CONSTRAINT ck_chunk_status CHECK (status IN ('LOADED','DECRYPTED','PATCHED','FAILED')),
    CONSTRAINT fk_chunk_batch FOREIGN KEY (batch_id) REFERENCES patch_batch(batch_id)
);

CREATE TABLE IF NOT EXISTS stg_patch_exp (
    batch_id     VARCHAR(40) NOT NULL,
    chunk_no     INT NOT NULL,
    row_no       INT NOT NULL,
    pan_enc      VARBINARY(512) NOT NULL,        -- PAN เข้ารหัส AES-256-CBC
    pan_hash     VARCHAR(64) NOT NULL,           -- hash ไว้ match โดยไม่ต้อง decrypt
    iv           VARBINARY(16) NULL,             -- NULL = IV ฝัง 16 bytes แรกของ pan_enc
    old_exp_date VARCHAR(4) NULL,
    new_exp_date VARCHAR(4) NOT NULL,
    row_status   VARCHAR(12) NOT NULL DEFAULT 'NEW',   -- NEW/VALID/REJECTED/DONE/FAILED
    error_code   VARCHAR(200) NULL,
    created_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (batch_id, row_no),
    KEY ix_stg_chunk (batch_id, chunk_no, row_status),
    KEY ix_stg_hash (pan_hash),
    KEY ix_stg_create (created_at),
    CONSTRAINT fk_stg_chunk FOREIGN KEY (batch_id, chunk_no) REFERENCES patch_chunk(batch_id, chunk_no)
);

CREATE TABLE IF NOT EXISTS stg_patch_exp_reject (
    reject_id   BIGINT AUTO_INCREMENT PRIMARY KEY,
    batch_id    VARCHAR(40) NOT NULL,
    row_no      INT NULL,
    pan_hash    VARCHAR(64) NULL,
    pan_masked  VARCHAR(19) NULL,
    reason_code VARCHAR(30) NOT NULL,
    reason_text VARCHAR(500) NULL,
    created_at  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY ix_reject_batch (batch_id, row_no)
);

-- มี PAN ที่ decrypt แล้ว: proc จะ set pan = NULL หลัง patch
CREATE TABLE IF NOT EXISTS dec_patch_exp (
    batch_id     VARCHAR(40) NOT NULL,
    row_no       INT NOT NULL,
    chunk_no     INT NOT NULL,
    pan          VARCHAR(19) NULL,
    pan_hash     VARCHAR(64) NOT NULL,
    old_exp_date VARCHAR(4) NULL,
    new_exp_date VARCHAR(4) NOT NULL,
    status       VARCHAR(12) NOT NULL DEFAULT 'READY',  -- READY/PATCHED/SKIPPED/FAILED
    error_code   VARCHAR(200) NULL,
    updated_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (batch_id, row_no),
    KEY ix_dec_chunk (batch_id, chunk_no, status),
    KEY ix_dec_pan (pan)
);

CREATE TABLE IF NOT EXISTS log_patch_exp (
    log_id          BIGINT AUTO_INCREMENT PRIMARY KEY,
    batch_id        VARCHAR(40) NOT NULL,
    row_no          INT NOT NULL,
    pan_hash        VARCHAR(64) NOT NULL,
    pan_masked      VARCHAR(19) NULL,
    exp_date_before VARCHAR(4) NULL,
    exp_date_after  VARCHAR(4) NULL,
    result          VARCHAR(12) NOT NULL,             -- PATCHED/SKIPPED/FAILED
    reason          VARCHAR(200) NULL,
    patched_by      VARCHAR(100) NOT NULL DEFAULT 'unknown',
    patched_at      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY ux_log_batch_row (batch_id, row_no),
    KEY ix_log_time (patched_at)
);

CREATE OR REPLACE VIEW v_patch_batch_summary AS
SELECT b.batch_id, b.source_run_date, b.status, b.total_rows_expected, b.rows_received,
       b.rows_valid, b.rows_rejected, b.rows_patched, b.rows_skipped, b.rows_failed, b.retry_count,
       (SELECT COUNT(*) FROM patch_chunk c WHERE c.batch_id = b.batch_id) AS chunks_total,
       (SELECT COUNT(*) FROM patch_chunk c WHERE c.batch_id = b.batch_id AND c.status = 'FAILED') AS chunks_failed,
       (b.total_rows_expected = b.rows_received) AS reconcile_ok,
       b.started_at, b.finished_at, b.error_message
FROM patch_batch b;
