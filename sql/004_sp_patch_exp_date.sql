
-- =====================================================================
-- 004_sp_patch_exp_date.sql
-- RNP PATCH EXP DATE
-- STG (Encrypted) -> DEC (Decrypted) -> VCACTX -> LOG
-- DEMO / UAT
-- =====================================================================

SET search_path = patch_exp, public;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------------
-- 1. Helper: MMYY -> YYMM
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION patch_exp.fn_exp_ym(p_mmyy TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
STRICT
AS $$
    SELECT SUBSTRING(p_mmyy, 3, 2) || SUBSTRING(p_mmyy, 1, 2);
$$;

-- ---------------------------------------------------------------------
-- 2. Helper: Mask PAN
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION patch_exp.fn_mask_pan(p_pan TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_pan IS NULL THEN NULL
        WHEN LENGTH(p_pan) <= 4 THEN '****'
        ELSE REPEAT('*', LENGTH(p_pan) - 4) || RIGHT(p_pan, 4)
    END;
$$;

-- ---------------------------------------------------------------------
-- 3. Main Procedure
-- ---------------------------------------------------------------------

CREATE OR REPLACE PROCEDURE patch_exp.sp_patch_exp_date(
    IN p_batch_id VARCHAR,
    IN p_secret_key TEXT
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    v_key           BYTEA;
    v_batch_status  TEXT;
    v_chunk         RECORD;
    v_row           RECORD;
    v_pan           TEXT;
    v_iv            BYTEA;
    v_ct            BYTEA;
    v_card_status   TEXT;
    v_card_exp      TEXT;
    v_reason        TEXT;
    v_error         TEXT;
    v_rows_failed   INT := 0;
    v_rows_patched  INT := 0;
    v_rows_skipped  INT := 0;
    v_ok            INT := 0;
    v_bad           INT := 0;
    v_abort         BOOLEAN := FALSE;
BEGIN

    -- =============================================================
    -- VALIDATE INPUT
    -- =============================================================

    IF p_batch_id IS NULL OR BTRIM(p_batch_id) = '' THEN
        RAISE EXCEPTION 'BATCH_ID_REQUIRED';
    END IF;

    IF p_secret_key IS NULL
       OR p_secret_key !~ '^[0-9A-Fa-f]{64}$'
    THEN
        RAISE EXCEPTION 'INVALID_SECRET_KEY';
    END IF;

    v_key := DECODE(p_secret_key, 'hex');

    IF OCTET_LENGTH(v_key) <> 32 THEN
        RAISE EXCEPTION 'AES256_KEY_MUST_BE_32_BYTES';
    END IF;

    -- =============================================================
    -- VALIDATE BATCH
    -- =============================================================

    SELECT status
    INTO v_batch_status
    FROM patch_exp.patch_batch
    WHERE batch_id = p_batch_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'BATCH_NOT_FOUND: %', p_batch_id;
    END IF;

    IF v_batch_status = 'COMPLETED' THEN
        RAISE NOTICE 'Batch % already completed.', p_batch_id;
        RETURN;
    END IF;

    IF v_batch_status NOT IN (
        'RECEIVED',
        'DECRYPTING',
        'DECRYPTED',
        'PATCHING',
        'PARTIAL',
        'FAILED'
    ) THEN
        RAISE EXCEPTION
            'BATCH_STATUS_NOT_ALLOWED: %',
            v_batch_status;
    END IF;

    IF NOT pg_try_advisory_lock(hashtext(p_batch_id)) THEN
        RAISE EXCEPTION 'BATCH_RUNNING: %', p_batch_id;
    END IF;

    UPDATE patch_exp.patch_batch
    SET status = 'DECRYPTING',
        started_at = COALESCE(started_at, NOW()),
        updated_at = NOW(),
        error_message = NULL
    WHERE batch_id = p_batch_id;

    -- =============================================================
    -- PROCESS CHUNKS
    -- One chunk = one commit unit.
    -- =============================================================

    FOR v_chunk IN
        SELECT chunk_no
        FROM patch_exp.patch_chunk
        WHERE batch_id = p_batch_id
          AND status <> 'PATCHED'
        ORDER BY chunk_no
    LOOP

        v_error := NULL;
        v_ok := 0;
        v_bad := 0;

        BEGIN

            UPDATE patch_exp.patch_chunk
            SET status = 'DECRYPTED',
                updated_at = NOW(),
                error_message = NULL
            WHERE batch_id = p_batch_id
              AND chunk_no = v_chunk.chunk_no;

            -- -----------------------------------------------------
            -- DECRYPT STG ROWS
            -- pan_enc = IV (16 bytes) + ciphertext
            -- or separate iv + ciphertext
            -- -----------------------------------------------------

            FOR v_row IN
                SELECT *
                FROM patch_exp.stg_patch_exp
                WHERE batch_id = p_batch_id
                  AND chunk_no = v_chunk.chunk_no
                  AND row_status IN ('NEW', 'FAILED')
                ORDER BY row_no
                FOR UPDATE
            LOOP

                BEGIN

                    IF v_row.pan_enc IS NULL
                       OR OCTET_LENGTH(v_row.pan_enc) <= 16
                    THEN
                        RAISE EXCEPTION 'INVALID_ENCRYPTED_PAN';
                    END IF;

                    IF v_row.iv IS NOT NULL THEN
                        v_iv := v_row.iv;
                        v_ct := v_row.pan_enc;
                    ELSE
                        v_iv := SUBSTRING(
                            v_row.pan_enc FROM 1 FOR 16
                        );

                        v_ct := SUBSTRING(
                            v_row.pan_enc FROM 17
                        );
                    END IF;

                    IF OCTET_LENGTH(v_iv) <> 16 THEN
                        RAISE EXCEPTION 'INVALID_AES_IV';
                    END IF;

                    v_pan := CONVERT_FROM(
                        patch_exp.decrypt_iv(
                            v_ct,
                            v_key,
                            v_iv,
                            'aes-cbc/pad:pkcs'
                        ),
                        'UTF8'
                    );

                    IF v_pan !~ '^[0-9]{13,19}$' THEN
                        RAISE EXCEPTION 'INVALID_PAN_FORMAT';
                    END IF;

                    IF v_row.old_exp_date IS NULL
                       OR v_row.old_exp_date !~
                          '^(0[1-9]|1[0-2])[0-9]{2}$'
                       OR v_row.new_exp_date IS NULL
                       OR v_row.new_exp_date !~
                          '^(0[1-9]|1[0-2])[0-9]{2}$'
                    THEN
                        RAISE EXCEPTION 'INVALID_EXP_DATE_FORMAT';
                    END IF;

                    INSERT INTO patch_exp.dec_patch_exp (
                        batch_id,
                        row_no,
                        chunk_no,
                        pan,
                        pan_hash,
                        old_exp_date,
                        new_exp_date,
                        status,
                        updated_at
                    )
                    VALUES (
                        p_batch_id,
                        v_row.row_no,
                        v_row.chunk_no,
                        v_pan,
                        v_row.pan_hash,
                        v_row.old_exp_date,
                        v_row.new_exp_date,
                        'READY',
                        NOW()
                    )
                    ON CONFLICT (batch_id, row_no)
                    DO UPDATE SET
                        chunk_no = EXCLUDED.chunk_no,
                        pan = EXCLUDED.pan,
                        pan_hash = EXCLUDED.pan_hash,
                        old_exp_date = EXCLUDED.old_exp_date,
                        new_exp_date = EXCLUDED.new_exp_date,
                        status = 'READY',
                        error_code = NULL,
                        updated_at = NOW();

                    UPDATE patch_exp.stg_patch_exp
                    SET row_status = 'VALID',
                        error_code = NULL
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                    DELETE FROM patch_exp.stg_patch_exp_reject
                    WHERE batch_id = p_batch_id AND row_no = v_row.row_no;

                    v_ok := v_ok + 1;

                EXCEPTION WHEN OTHERS THEN

                    v_error := SQLERRM;
                    v_bad := v_bad + 1;

                    UPDATE patch_exp.stg_patch_exp
                    SET row_status = 'FAILED',
                        error_code = LEFT(v_error, 200)
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                    DELETE FROM patch_exp.stg_patch_exp_reject
                    WHERE batch_id = p_batch_id AND row_no = v_row.row_no;

                    INSERT INTO patch_exp.stg_patch_exp_reject (
                        batch_id,
                        row_no,
                        pan_hash,
                        reason_code,
                        reason_text
                    )
                    VALUES (
                        p_batch_id,
                        v_row.row_no,
                        v_row.pan_hash,
                        'DECRYPT_FAILED',
                        LEFT(v_error, 500)
                    );

                END;

            END LOOP;

            -- every row failed to decrypt = wrong key / wrong data set -> stop whole batch
            IF v_ok = 0 AND v_bad > 0 THEN
                RAISE EXCEPTION 'KEY_SUSPECT: all % rows failed to decrypt', v_bad;
            END IF;

            -- -----------------------------------------------------
            -- PATCH DECRYPTED DATA
            -- Only INACTIVE cards can be patched.
            -- New EXP must be earlier than old EXP.
            -- -----------------------------------------------------

            UPDATE patch_exp.patch_batch
            SET status = 'PATCHING',
                updated_at = NOW()
            WHERE batch_id = p_batch_id;

            FOR v_row IN
                SELECT *
                FROM patch_exp.dec_patch_exp
                WHERE batch_id = p_batch_id
                  AND chunk_no = v_chunk.chunk_no
                  AND status = 'READY'
                ORDER BY row_no
                FOR UPDATE
            LOOP

                v_reason := NULL;
                v_card_status := NULL;
                v_card_exp := NULL;

                SELECT card_status, exp_date
                INTO v_card_status, v_card_exp
                FROM public.vcactx
                WHERE card_no = v_row.pan
                FOR UPDATE;

                IF NOT FOUND THEN

                    v_reason := 'CARD_NOT_FOUND';

                ELSIF v_card_status <> 'INACTIVE' THEN

                    v_reason := 'NOT_INACTIVE';

                ELSIF v_card_exp <> v_row.old_exp_date THEN

                    v_reason := 'OLD_EXP_MISMATCH';

                ELSIF patch_exp.fn_exp_ym(v_row.new_exp_date)
                    >= patch_exp.fn_exp_ym(v_row.old_exp_date) THEN

                    v_reason := 'NEW_EXP_NOT_LOWER';

                END IF;

                -- -------------------------------------------------
                -- UPDATE VCACTX
                -- -------------------------------------------------

                IF v_reason IS NULL THEN

                    UPDATE public.vcactx
                    SET exp_date = v_row.new_exp_date,
                        updated_at = NOW()
                    WHERE card_no = v_row.pan
                      AND card_status = 'INACTIVE'
                      AND exp_date = v_row.old_exp_date;

                    IF NOT FOUND THEN
                        v_reason := 'UPDATE_CONFLICT';
                    END IF;

                END IF;

                -- -------------------------------------------------
                -- SUCCESS
                -- -------------------------------------------------

                IF v_reason IS NULL THEN

                    INSERT INTO patch_exp.log_patch_exp (
                        batch_id,
                        row_no,
                        pan_hash,
                        pan_masked,
                        exp_date_before,
                        exp_date_after,
                        result,
                        reason
                    )
                    VALUES (
                        p_batch_id,
                        v_row.row_no,
                        v_row.pan_hash,
                        patch_exp.fn_mask_pan(v_row.pan),
                        v_row.old_exp_date,
                        v_row.new_exp_date,
                        'PATCHED',
                        'INACTIVE_EXP_REDUCED'
                    )
                    ON CONFLICT (batch_id, row_no)
                    DO UPDATE SET pan_masked = EXCLUDED.pan_masked,
                                  exp_date_before = EXCLUDED.exp_date_before,
                                  exp_date_after  = EXCLUDED.exp_date_after,
                                  result = EXCLUDED.result,
                                  reason = EXCLUDED.reason,
                                  patched_at = NOW();

                    UPDATE patch_exp.dec_patch_exp
                    SET status = 'PATCHED',
                        pan = NULL,
                        error_code = NULL,
                        updated_at = NOW()
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                    UPDATE patch_exp.stg_patch_exp
                    SET row_status = 'DONE',
                        error_code = NULL
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                -- -------------------------------------------------
                -- SKIPPED / FAILED
                -- -------------------------------------------------

                ELSE

                    INSERT INTO patch_exp.log_patch_exp (
                        batch_id,
                        row_no,
                        pan_hash,
                        pan_masked,
                        exp_date_before,
                        exp_date_after,
                        result,
                        reason
                    )
                    VALUES (
                        p_batch_id,
                        v_row.row_no,
                        v_row.pan_hash,
                        patch_exp.fn_mask_pan(v_row.pan),
                        v_card_exp,
                        v_row.new_exp_date,
                        CASE
                            WHEN v_reason = 'NOT_INACTIVE'
                                THEN 'SKIPPED'
                            ELSE 'FAILED'
                        END,
                        v_reason
                    )
                    ON CONFLICT (batch_id, row_no)
                    DO UPDATE SET pan_masked = EXCLUDED.pan_masked,
                                  exp_date_before = EXCLUDED.exp_date_before,
                                  exp_date_after  = EXCLUDED.exp_date_after,
                                  result = EXCLUDED.result,
                                  reason = EXCLUDED.reason,
                                  patched_at = NOW();

                    UPDATE patch_exp.dec_patch_exp
                    SET status = CASE
                            WHEN v_reason = 'NOT_INACTIVE'
                                THEN 'SKIPPED'
                            ELSE 'FAILED'
                        END,
                        pan = NULL,
                        error_code = v_reason,
                        updated_at = NOW()
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                    UPDATE patch_exp.stg_patch_exp
                    SET row_status = CASE
                            WHEN v_reason = 'NOT_INACTIVE'
                                THEN 'DONE'
                            ELSE 'FAILED'
                        END,
                        error_code = v_reason
                    WHERE batch_id = p_batch_id
                      AND row_no = v_row.row_no;

                END IF;

            END LOOP;

            -- -----------------------------------------------------
            -- MARK CHUNK COMPLETE
            -- -----------------------------------------------------

            UPDATE patch_exp.patch_chunk
            SET status = CASE WHEN EXISTS (
                        SELECT 1 FROM patch_exp.stg_patch_exp
                        WHERE batch_id = p_batch_id
                          AND chunk_no = v_chunk.chunk_no
                          AND row_status = 'FAILED')
                    THEN 'FAILED' ELSE 'PATCHED' END,
                updated_at = NOW(),
                error_message = NULL
            WHERE batch_id = p_batch_id
              AND chunk_no = v_chunk.chunk_no;

        EXCEPTION WHEN OTHERS THEN

            -- All changes inside this chunk are rolled back.
            v_error := SQLERRM;

            UPDATE patch_exp.patch_chunk
            SET status = 'FAILED',
                attempt = attempt + 1,
                error_message = LEFT(v_error, 500),
                updated_at = NOW()
            WHERE batch_id = p_batch_id
              AND chunk_no = v_chunk.chunk_no;

            IF v_error LIKE 'KEY_SUSPECT%' THEN
                v_abort := TRUE;
            END IF;

        END;

        -- Commit only after the chunk block has ended.
        COMMIT;
        EXIT WHEN v_abort;

    END LOOP;

    -- =============================================================
    -- FINAL COUNTS
    -- =============================================================

    SELECT COUNT(*)
    INTO v_rows_patched
    FROM patch_exp.log_patch_exp
    WHERE batch_id = p_batch_id
      AND result = 'PATCHED';

    SELECT COUNT(*)
    INTO v_rows_skipped
    FROM patch_exp.log_patch_exp
    WHERE batch_id = p_batch_id
      AND result = 'SKIPPED';

    SELECT COUNT(*)
    INTO v_rows_failed
    FROM patch_exp.stg_patch_exp
    WHERE batch_id = p_batch_id
      AND row_status = 'FAILED';

    UPDATE patch_exp.patch_batch
    SET rows_patched = v_rows_patched,
        rows_skipped = v_rows_skipped,
        rows_failed = v_rows_failed,
        status = CASE
            WHEN EXISTS (
                SELECT 1
                FROM patch_exp.patch_chunk
                WHERE batch_id = p_batch_id
                  AND status = 'FAILED'
            )
            OR v_rows_failed > 0
            OR EXISTS (
                SELECT 1
                FROM patch_exp.log_patch_exp
                WHERE batch_id = p_batch_id
                  AND result = 'FAILED'
            )
            THEN CASE WHEN v_abort THEN 'FAILED' ELSE 'PARTIAL' END
            ELSE 'COMPLETED'
        END,
        error_message = CASE WHEN v_abort THEN LEFT(v_error, 500) ELSE NULL END,
        finished_at = NOW(),
        updated_at = NOW()
    WHERE batch_id = p_batch_id;

    COMMIT;

    PERFORM pg_advisory_unlock(hashtext(p_batch_id));

    RAISE NOTICE
        'Batch % completed. Patched=%, Skipped=%, Failed=%',
        p_batch_id,
        v_rows_patched,
        v_rows_skipped,
        v_rows_failed;

END;
$procedure$;
