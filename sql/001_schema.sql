
-- =====================================================================
-- 001_schema.sql
-- RNP PATCH EXP DATE : DATABASE SCHEMA
-- PostgreSQL / GaussDB compatible (verify extensions on target DB)
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS patch_exp;
SET search_path = patch_exp, public;

-- ---------------------------------------------------------------------
-- 1. BATCH HEADER
-- ---------------------------------------------------------------------

CREATE TABLE patch_batch (
    batch_id              VARCHAR(40) PRIMARY KEY,
    source_run_date       DATE NOT NULL,
    status                VARCHAR(20) NOT NULL DEFAULT 'RECEIVING',

    total_rows_expected   INT,
    total_chunks_expected INT,

    rows_received         INT NOT NULL DEFAULT 0,
    rows_valid            INT NOT NULL DEFAULT 0,
    rows_rejected         INT NOT NULL DEFAULT 0,
    rows_patched          INT NOT NULL DEFAULT 0,
    rows_skipped          INT NOT NULL DEFAULT 0,
    rows_failed           INT NOT NULL DEFAULT 0,

    retry_count           INT NOT NULL DEFAULT 0,
    key_version           VARCHAR(20),
    source_checksum       VARCHAR(64),

    error_message         VARCHAR(2000),

    started_at            TIMESTAMP NOT NULL DEFAULT now(),
    finished_at           TIMESTAMP,
    updated_at            TIMESTAMP NOT NULL DEFAULT now(),

    CONSTRAINT ck_batch_status CHECK (
        status IN (
            'RECEIVING',
            'RECEIVED',
            'DECRYPTING',
            'DECRYPTED',
            'PATCHING',
            'COMPLETED',
            'PARTIAL',
            'FAILED',
            'CANCELLED'
        )
    )
);

-- ---------------------------------------------------------------------
-- 2. CHUNK CONTROL
-- ---------------------------------------------------------------------

CREATE TABLE patch_chunk (
    batch_id       VARCHAR(40) NOT NULL
                   REFERENCES patch_batch(batch_id),
    chunk_no       INT NOT NULL,
    row_count      INT NOT NULL,
    chunk_checksum VARCHAR(64),

    status         VARCHAR(20) NOT NULL DEFAULT 'LOADED',
    attempt        INT NOT NULL DEFAULT 1,
    error_message  VARCHAR(2000),

    created_at     TIMESTAMP NOT NULL DEFAULT now(),
    updated_at     TIMESTAMP NOT NULL DEFAULT now(),

    PRIMARY KEY (batch_id, chunk_no),

    CONSTRAINT ck_chunk_status CHECK (
        status IN ('LOADED', 'DECRYPTED', 'PATCHED', 'FAILED')
    )
);

-- ---------------------------------------------------------------------
-- 3. STAGING : ENCRYPTED PAN
-- ---------------------------------------------------------------------

CREATE TABLE stg_patch_exp (
    batch_id       VARCHAR(40) NOT NULL,
    chunk_no       INT NOT NULL,
    row_no         INT NOT NULL,

    pan_enc        BYTEA NOT NULL,
    pan_hash       VARCHAR(64) NOT NULL,
    iv             BYTEA,

    old_exp_date   VARCHAR(4),
    new_exp_date   VARCHAR(4) NOT NULL,

    row_status     VARCHAR(12) NOT NULL DEFAULT 'NEW',
    error_code     VARCHAR(30),

    created_at     TIMESTAMP NOT NULL DEFAULT now(),

    PRIMARY KEY (batch_id, row_no),

    FOREIGN KEY (batch_id, chunk_no)
        REFERENCES patch_chunk(batch_id, chunk_no),

    CONSTRAINT ck_stg_row_status CHECK (
        row_status IN ('NEW', 'VALID', 'REJECTED', 'DONE', 'FAILED')
    )
);

CREATE INDEX ix_stg_chunk
    ON stg_patch_exp(batch_id, chunk_no, row_status);

CREATE INDEX ix_stg_hash
    ON stg_patch_exp(pan_hash);

CREATE INDEX ix_stg_create
    ON stg_patch_exp(created_at);

-- ---------------------------------------------------------------------
-- 4. REJECT TABLE
-- ---------------------------------------------------------------------

CREATE TABLE stg_patch_exp_reject (
    reject_id    BIGSERIAL PRIMARY KEY,
    batch_id     VARCHAR(40) NOT NULL,
    row_no       INT,
    pan_hash     VARCHAR(64),
    pan_masked   VARCHAR(19),
    reason_code  VARCHAR(30) NOT NULL,
    reason_text  VARCHAR(500),
    created_at   TIMESTAMP NOT NULL DEFAULT now()
);

CREATE INDEX ix_reject_batch
    ON stg_patch_exp_reject(batch_id);

-- ---------------------------------------------------------------------
-- 5. DECRYPTED WORKING TABLE
-- PAN must allow NULL after successful patch (PAN SCRUB)
-- ---------------------------------------------------------------------

CREATE TABLE dec_patch_exp (
    batch_id       VARCHAR(40) NOT NULL,
    row_no         INT NOT NULL,
    chunk_no       INT NOT NULL,

    pan            VARCHAR(19),
    pan_hash       VARCHAR(64) NOT NULL,

    old_exp_date   VARCHAR(4),
    new_exp_date   VARCHAR(4) NOT NULL,

    status         VARCHAR(12) NOT NULL DEFAULT 'READY',
    error_code     VARCHAR(30),

    updated_at     TIMESTAMP NOT NULL DEFAULT now(),

    PRIMARY KEY (batch_id, row_no),

    CONSTRAINT ck_dec_status CHECK (
        status IN ('READY', 'PATCHED', 'SKIPPED', 'FAILED')
    )
);

CREATE INDEX ix_dec_chunk
    ON dec_patch_exp(batch_id, chunk_no, status);

-- ---------------------------------------------------------------------
-- 6. PATCH LOG
-- ---------------------------------------------------------------------

CREATE TABLE log_patch_exp (
    log_id          BIGSERIAL PRIMARY KEY,

    batch_id        VARCHAR(40) NOT NULL,
    row_no          INT NOT NULL,

    pan_hash        VARCHAR(64) NOT NULL,
    pan_masked      VARCHAR(19),

    exp_date_before VARCHAR(4),
    exp_date_after  VARCHAR(4),

    result          VARCHAR(12) NOT NULL,
    reason          VARCHAR(200),

    patched_by      VARCHAR(60) NOT NULL DEFAULT current_user,
    patched_at      TIMESTAMP NOT NULL DEFAULT now(),

    UNIQUE (batch_id, row_no),

    CONSTRAINT ck_log_result CHECK (
        result IN ('PATCHED', 'SKIPPED', 'FAILED')
    )
);

CREATE INDEX ix_log_batch
    ON log_patch_exp(batch_id);

CREATE INDEX ix_log_time
    ON log_patch_exp(patched_at);

-- ---------------------------------------------------------------------
-- 7. SUMMARY VIEW
-- ---------------------------------------------------------------------

CREATE OR REPLACE VIEW v_patch_batch_summary AS
SELECT
    b.batch_id,
    b.source_run_date,
    b.status,

    b.total_rows_expected,
    b.rows_received,
    b.rows_valid,
    b.rows_rejected,
    b.rows_patched,
    b.rows_skipped,
    b.rows_failed,

    b.retry_count,

    (
        SELECT COUNT(*)
        FROM patch_chunk c
        WHERE c.batch_id = b.batch_id
    ) AS chunks_total,

    (
        SELECT COUNT(*)
        FROM patch_chunk c
        WHERE c.batch_id = b.batch_id
          AND c.status = 'FAILED'
    ) AS chunks_failed,

    (b.total_rows_expected = b.rows_received) AS reconcile_ok,

    b.started_at,
    b.finished_at,
    b.error_message

FROM patch_batch b;

-- ---------------------------------------------------------------------
-- 8. PURGE PROCEDURE
-- ---------------------------------------------------------------------

CREATE OR REPLACE PROCEDURE sp_purge_patch_exp(
    p_days INT DEFAULT 7
)
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_days IS NULL OR p_days < 1 THEN
        RAISE EXCEPTION 'INVALID_PURGE_DAYS';
    END IF;

    -- Delete encrypted staging
    DELETE FROM stg_patch_exp
    WHERE created_at < now() - make_interval(days => p_days);

    DELETE FROM stg_patch_exp_reject
    WHERE created_at < now() - make_interval(days => p_days);

    -- DEC contains decrypted PAN. Keep only recent working data.
    DELETE FROM dec_patch_exp
    WHERE updated_at < now() - make_interval(days => 1);

    DELETE FROM log_patch_exp
    WHERE patched_at < now() - make_interval(days => p_days);

    -- Delete chunks before batch because of FK
    DELETE FROM patch_chunk
    WHERE created_at < now() - make_interval(days => p_days)
      AND NOT EXISTS (
          SELECT 1
          FROM stg_patch_exp s
          WHERE s.batch_id = patch_chunk.batch_id
            AND s.chunk_no = patch_chunk.chunk_no
      );

    DELETE FROM patch_batch b
    WHERE b.started_at < now() - make_interval(days => p_days)
      AND b.status IN ('COMPLETED', 'CANCELLED')
      AND NOT EXISTS (
          SELECT 1
          FROM patch_chunk c
          WHERE c.batch_id = b.batch_id
      );
END;
$$;
