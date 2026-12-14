
-- =====================================================================
-- 006_demo.sql
-- RNP PATCH EXP DATE : END-TO-END DEMO
-- DEMO / UAT ONLY
--
-- Source       : mock_source.mock_dataview
-- Target       : public.vcactx
-- Batch size   : 7,500 inactive cards
-- Chunk size   : 2,000 rows
-- Encryption   : AES-256-CBC / PKCS padding
-- =====================================================================

\set ON_ERROR_STOP on

SET search_path = patch_exp, public;

-- ---------------------------------------------------------------------
-- DEMO CONFIGURATION
-- ---------------------------------------------------------------------

\set batch_id 'demo_20261215_0001'
\set secret_key '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'

-- ---------------------------------------------------------------------
-- 1. CHECK SOURCE
-- ---------------------------------------------------------------------

DO $$
BEGIN
    IF to_regclass('mock_source.mock_dataview') IS NULL THEN
        RAISE EXCEPTION
            'MOCK_SOURCE_NOT_FOUND: run 002_mock_dataview.sql first';
    END IF;

    IF to_regclass('public.vcactx') IS NULL THEN
        RAISE EXCEPTION
            'VCACTX_NOT_FOUND: run 000_mock_env.sql first';
    END IF;

    IF (SELECT COUNT(*) FROM mock_source.mock_dataview) <> 10000 THEN
        RAISE EXCEPTION
            'MOCK_SOURCE_COUNT_MUST_BE_10000';
    END IF;
END;
$$;

-- ---------------------------------------------------------------------
-- 2. RESET PREVIOUS DEMO BATCH
-- This demo batch ID is intentionally reusable.
-- ---------------------------------------------------------------------

BEGIN;

DELETE FROM patch_exp.log_patch_exp
WHERE batch_id = :'batch_id';

DELETE FROM patch_exp.dec_patch_exp
WHERE batch_id = :'batch_id';

DELETE FROM patch_exp.stg_patch_exp_reject
WHERE batch_id = :'batch_id';

DELETE FROM patch_exp.stg_patch_exp
WHERE batch_id = :'batch_id';

DELETE FROM patch_exp.patch_chunk
WHERE batch_id = :'batch_id';

DELETE FROM patch_exp.patch_batch
WHERE batch_id = :'batch_id';

-- Reset target cards from source.
DELETE FROM public.vcactx;

INSERT INTO public.vcactx (
    customer_id,
    card_id,
    card_no,
    card_status,
    exp_date,
    source_system,
    created_at,
    updated_at
)
SELECT
    customer_id,
    card_id,
    card_no,
    card_status,
    exp_date,
    source_system,
    created_at,
    updated_at
FROM mock_source.mock_dataview
ORDER BY record_id;

COMMIT;

-- ---------------------------------------------------------------------
-- 3. PREPARE INACTIVE CARDS FOR PATCH
--
-- For each customer:
--   Find ACTIVE card EXP.
--   Set new INACTIVE EXP = ACTIVE EXP - 1 month.
--
-- Example:
--   ACTIVE   = 0827
--   INACTIVE = 1230
--   NEW EXP  = 0727
--
-- This makes ACTIVE card the latest-expiry card.
-- ---------------------------------------------------------------------

DROP TABLE IF EXISTS demo_patch_rows;

CREATE TEMP TABLE demo_patch_rows
ON COMMIT PRESERVE ROWS
AS
WITH active_cards AS (
    SELECT
        customer_id,
        exp_date AS active_exp_date
    FROM public.vcactx
    WHERE card_status = 'ACTIVE'
),
inactive_cards AS (
    SELECT
        i.customer_id,
        i.card_id,
        i.card_no,
        i.exp_date AS old_exp_date,
        a.active_exp_date,

        TO_CHAR(
            TO_DATE('01' || a.active_exp_date, 'DDMMYY')
                - INTERVAL '1 month',
            'MMYY'
        ) AS new_exp_date

    FROM public.vcactx i
    JOIN active_cards a
      ON a.customer_id = i.customer_id
    WHERE i.card_status = 'INACTIVE'
),
numbered AS (
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY customer_id, card_id
        )::INT AS row_no,

        customer_id,
        card_id,
        card_no,
        old_exp_date,
        active_exp_date,
        new_exp_date

    FROM inactive_cards
)
SELECT
    row_no,
    ((row_no - 1) / 2000 + 1)::INT AS chunk_no,
    customer_id,
    card_id,
    card_no,
    old_exp_date,
    active_exp_date,
    new_exp_date
FROM numbered;

-- ---------------------------------------------------------------------
-- 4. VALIDATE DEMO DATA
-- ---------------------------------------------------------------------

DO $$
DECLARE
    v_total INT;
    v_invalid INT;
BEGIN
    SELECT COUNT(*)
    INTO v_total
    FROM demo_patch_rows;

    IF v_total <> 7500 THEN
        RAISE EXCEPTION
            'EXPECTED_7500_INACTIVE_CARDS, FOUND %',
            v_total;
    END IF;

    SELECT COUNT(*)
    INTO v_invalid
    FROM demo_patch_rows
    WHERE patch_exp.fn_exp_ym(new_exp_date)
          >= patch_exp.fn_exp_ym(old_exp_date)
       OR patch_exp.fn_exp_ym(new_exp_date)
          >= patch_exp.fn_exp_ym(active_exp_date);

    IF v_invalid > 0 THEN
        RAISE EXCEPTION
            'INVALID_NEW_EXP_DATE_ROWS: %',
            v_invalid;
    END IF;
END;
$$;

-- ---------------------------------------------------------------------
-- 5. CREATE BATCH HEADER
-- ---------------------------------------------------------------------

INSERT INTO patch_exp.patch_batch (
    batch_id,
    source_run_date,
    status,
    total_rows_expected,
    total_chunks_expected,
    rows_received,
    rows_valid,
    rows_rejected,
    rows_patched,
    rows_skipped,
    rows_failed,
    retry_count,
    key_version,
    started_at,
    updated_at
)
SELECT
    :'batch_id',
    CURRENT_DATE,
    'RECEIVED',
    COUNT(*),
    COUNT(DISTINCT chunk_no),
    COUNT(*),
    COUNT(*),
    0,
    0,
    0,
    0,
    0,
    'DEMO_AES256_V1',
    NOW(),
    NOW()
FROM demo_patch_rows;

-- ---------------------------------------------------------------------
-- 6. CREATE CHUNK METADATA
-- ---------------------------------------------------------------------

INSERT INTO patch_exp.patch_chunk (
    batch_id,
    chunk_no,
    row_count,
    status,
    attempt,
    created_at,
    updated_at
)
SELECT
    :'batch_id',
    chunk_no,
    COUNT(*),
    'LOADED',
    0,
    NOW(),
    NOW()
FROM demo_patch_rows
GROUP BY chunk_no
ORDER BY chunk_no;

-- ---------------------------------------------------------------------
-- 7. ENCRYPT PAN AND LOAD STG
--
-- IV is stored separately.
-- pan_enc contains ciphertext only.
-- ---------------------------------------------------------------------

INSERT INTO patch_exp.stg_patch_exp (
    batch_id,
    chunk_no,
    row_no,
    pan_enc,
    pan_hash,
    iv,
    old_exp_date,
    new_exp_date,
    row_status,
    created_at
)
SELECT
    :'batch_id',
    d.chunk_no,
    d.row_no,

    patch_exp.encrypt_iv(
        CONVERT_TO(d.card_no, 'UTF8'),
        DECODE(:'secret_key', 'hex'),
        crypto.iv,
        'aes-cbc/pad:pkcs'
    ),

    ENCODE(
        patch_exp.hmac(
            CONVERT_TO(d.card_no, 'UTF8'),
            DECODE(:'secret_key', 'hex'),
            'sha256'
        ),
        'hex'
    ),

    crypto.iv,
    d.old_exp_date,
    d.new_exp_date,
    'NEW',
    NOW()

FROM demo_patch_rows d
CROSS JOIN LATERAL (
    SELECT patch_exp.gen_random_bytes(16) AS iv
) crypto
ORDER BY d.row_no;

-- ---------------------------------------------------------------------
-- 8. COMMIT STG BEFORE PROCEDURE CALL
-- The procedure performs COMMIT per chunk.
-- ---------------------------------------------------------------------

COMMIT;

-- ---------------------------------------------------------------------
-- 9. VERIFY BATCH BEFORE PATCH
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'BEFORE PATCH'
\echo '=============================================================='

SELECT
    batch_id,
    status,
    total_rows_expected,
    total_chunks_expected,
    rows_received,
    rows_valid
FROM patch_exp.patch_batch
WHERE batch_id = :'batch_id';

SELECT
    chunk_no,
    row_count,
    status
FROM patch_exp.patch_chunk
WHERE batch_id = :'batch_id'
ORDER BY chunk_no;

-- Pointer = card with latest chronological MMYY.
SELECT
    card_status,
    COUNT(*) AS pointer_count
FROM (
    SELECT DISTINCT ON (customer_id)
        customer_id,
        card_status,
        exp_date
    FROM public.vcactx
    ORDER BY
        customer_id,
        SUBSTRING(exp_date, 3, 2)::INT DESC,
        SUBSTRING(exp_date, 1, 2)::INT DESC,
        card_id
) pointer_before
GROUP BY card_status
ORDER BY card_status;

-- ---------------------------------------------------------------------
-- 10. EXECUTE PATCH
-- CALL must NOT be inside BEGIN / COMMIT.
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'EXECUTING PATCH PROCEDURE'
\echo '=============================================================='

CALL patch_exp.sp_patch_exp_date(
    :'batch_id',
    :'secret_key'
);

-- ---------------------------------------------------------------------
-- 11. VERIFY PATCH RESULTS
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'PATCH LOG SUMMARY'
\echo '=============================================================='

SELECT
    result,
    reason,
    COUNT(*) AS total_rows
FROM patch_exp.log_patch_exp
WHERE batch_id = :'batch_id'
GROUP BY result, reason
ORDER BY result, reason;

-- ---------------------------------------------------------------------
-- 12. VERIFY VCACTX AFTER PATCH
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'AFTER PATCH : POINTER SUMMARY'
\echo '=============================================================='

SELECT
    card_status,
    COUNT(*) AS pointer_count
FROM (
    SELECT DISTINCT ON (customer_id)
        customer_id,
        card_status,
        exp_date
    FROM public.vcactx
    ORDER BY
        customer_id,
        SUBSTRING(exp_date, 3, 2)::INT DESC,
        SUBSTRING(exp_date, 1, 2)::INT DESC,
        card_id
) pointer_after
GROUP BY card_status
ORDER BY card_status;

-- ---------------------------------------------------------------------
-- 13. BEFORE / AFTER SAMPLE
-- ---------------------------------------------------------------------

SELECT
    customer_id,
    card_id,
    card_status,
    exp_date,
    source_system
FROM public.vcactx
WHERE customer_id = 'CUST0000001'
ORDER BY
    SUBSTRING(exp_date, 3, 2)::INT DESC,
    SUBSTRING(exp_date, 1, 2)::INT DESC,
    card_id;

-- ---------------------------------------------------------------------
-- 14. VERIFY PAN SCRUBBING
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'PAN SCRUBBING CHECK'
\echo '=============================================================='

SELECT
    COUNT(*) AS total_dec_rows,
    COUNT(*) FILTER (WHERE pan IS NULL) AS pan_scrubbed,
    COUNT(*) FILTER (WHERE pan IS NOT NULL) AS pan_remaining
FROM patch_exp.dec_patch_exp
WHERE batch_id = :'batch_id';

-- ---------------------------------------------------------------------
-- 15. BATCH SUMMARY
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'FINAL BATCH SUMMARY'
\echo '=============================================================='

SELECT *
FROM patch_exp.v_patch_batch_summary
WHERE batch_id = :'batch_id';

-- ---------------------------------------------------------------------
-- 16. IDEMPOTENCY TEST
-- Call the same completed batch again.
-- It should not patch again or create extra logs.
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'IDEMPOTENCY TEST'
\echo '=============================================================='

SELECT COUNT(*) AS log_count_before
FROM patch_exp.log_patch_exp
WHERE batch_id = :'batch_id';

CALL patch_exp.sp_patch_exp_date(
    :'batch_id',
    :'secret_key'
);

SELECT COUNT(*) AS log_count_after
FROM patch_exp.log_patch_exp
WHERE batch_id = :'batch_id';

-- ---------------------------------------------------------------------
-- END
-- ---------------------------------------------------------------------

\echo
\echo '=============================================================='
\echo 'DEMO FINISHED'
\echo '=============================================================='
