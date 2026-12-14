-- =====================================================================
-- 002_sp_patch_exp_date.sql   (รันต่อจาก 001_schema.sql)
-- Flow ต่อ chunk (commit ทุก chunk เพื่อ resume ได้):
--   A) decrypt STG -> dec_patch_exp          (chunk: LOADED   -> DECRYPTED)
--   B) lock + snapshot Before -> log -> UPDATE vcactx -> scrub PAN  (-> PATCHED)
-- ถ้า chunk ไหนพลาด: rollback เฉพาะ chunk นั้น, ตั้ง FAILED, ทำ chunk ถัดไปต่อ
-- NOTE: ห้ามใส่ SECURITY DEFINER หรือ SET ใน procedure นี้ เพราะจะ COMMIT ภายในไม่ได้
-- =====================================================================
SET search_path = patch_exp, public;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- ถ้าเป็น GaussDB ต้องเปลี่ยน decrypt_iv เป็นฟังก์ชันที่รองรับ AES-256-CBC

-- ---- schema tweaks (ควรรวมเข้า 001_schema.sql ด้วย) -------------------
ALTER TABLE dec_patch_exp ALTER COLUMN pan DROP NOT NULL;               -- scrub PAN หลัง patch
ALTER TABLE dec_patch_exp ADD COLUMN IF NOT EXISTS old_exp_date VARCHAR(4);  -- ไว้เช็ก drift

-- ---- helpers ---------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_exp_ym(p_mmyy TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$ SELECT substr(p_mmyy,3,2) || substr(p_mmyy,1,2) $$;   -- MMYY -> YYMM

CREATE OR REPLACE FUNCTION fn_mask_pan(p_pan TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_pan IS NULL THEN NULL
              WHEN length(p_pan) < 10 THEN repeat('*', length(p_pan))
              ELSE left(p_pan,6) || repeat('*', length(p_pan)-10) || right(p_pan,4) END
$$;

-- ---- main procedure --------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_patch_exp_date(p_batch_id VARCHAR, p_secret_key TEXT)
LANGUAGE plpgsql AS $$
DECLARE
    v_key      bytea;
    v_status   text;
    v_chunks   int[];
    v_chunk_no int;
    v_row      record;
    v_pan      text;
    v_ct       bytea;
    v_iv       bytea;
    v_ok       int;
    v_bad      int;
    v_expected int;
    v_updated  int;
    v_err      text;
    v_abort    boolean := false;
    v_open     int;
    v_patched  int;
    v_failed   int;
    v_final    text;
BEGIN
    -- 0) key: hex 64 ตัว = 32 bytes (AES-256) ------------------------------
    BEGIN
        v_key := decode(p_secret_key, 'hex');
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'KEY_FORMAT: secret key must be hex';
    END;
    IF length(v_key) <> 32 THEN
        RAISE EXCEPTION 'KEY_FORMAT: AES-256 key must be 32 bytes';
    END IF;

    -- 1) idempotent guard --------------------------------------------------
    SELECT status INTO v_status FROM patch_batch WHERE batch_id = p_batch_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BATCH_NOT_FOUND: %', p_batch_id;
    END IF;
    IF v_status = 'COMPLETED' THEN
        RETURN;                                   -- รันซ้ำ batch ที่เสร็จแล้ว = ไม่ทำอะไร
    END IF;
    IF v_status NOT IN ('RECEIVED','DECRYPTING','DECRYPTED','PATCHING','PARTIAL','FAILED') THEN
        RAISE EXCEPTION 'BATCH_STATE_INVALID: status=%', v_status;
    END IF;

    UPDATE patch_batch SET status='DECRYPTING', error_message=NULL, finished_at=NULL, updated_at=now()
     WHERE batch_id = p_batch_id;
    COMMIT;

    SELECT array_agg(chunk_no ORDER BY chunk_no) INTO v_chunks
      FROM patch_chunk
     WHERE batch_id = p_batch_id AND status IN ('LOADED','DECRYPTED','FAILED');

    -- 2) per chunk ---------------------------------------------------------
    FOREACH v_chunk_no IN ARRAY COALESCE(v_chunks, ARRAY[]::int[]) LOOP
        BEGIN   -- ===== sub-transaction: error ใน chunk นี้ rollback เฉพาะ chunk =====
            ------------------------------------------------------------------
            -- A) DECRYPT  (ข้ามแถวที่ decrypt ไปแล้ว -> resume ได้)
            ------------------------------------------------------------------
            v_ok := 0; v_bad := 0;
            FOR v_row IN
                SELECT s.row_no, s.pan_enc, s.iv, s.pan_hash, s.old_exp_date, s.new_exp_date
                  FROM stg_patch_exp s
                 WHERE s.batch_id = p_batch_id AND s.chunk_no = v_chunk_no AND s.row_status = 'VALID'
                   AND NOT EXISTS (SELECT 1 FROM dec_patch_exp d
                                    WHERE d.batch_id = s.batch_id AND d.row_no = s.row_no)
                 ORDER BY s.row_no
            LOOP
                BEGIN
                    IF v_row.iv IS NULL THEN                       -- IV ฝังหน้า ciphertext 16 bytes
                        v_iv := substring(v_row.pan_enc FROM 1 FOR 16);
                        v_ct := substring(v_row.pan_enc FROM 17);
                    ELSE
                        v_iv := v_row.iv;
                        v_ct := v_row.pan_enc;
                    END IF;
                    v_pan := convert_from(decrypt_iv(v_ct, v_key, v_iv, 'aes-cbc/pad:pkcs'), 'UTF8');
                    IF v_pan !~ '^[0-9]{13,19}$' THEN
                        RAISE EXCEPTION 'PAN_FORMAT';
                    END IF;
                    INSERT INTO dec_patch_exp (batch_id,row_no,chunk_no,pan,pan_hash,old_exp_date,new_exp_date,status)
                    VALUES (p_batch_id, v_row.row_no, v_chunk_no, v_pan, v_row.pan_hash,
                            v_row.old_exp_date, v_row.new_exp_date, 'READY');
                    v_ok := v_ok + 1;
                EXCEPTION WHEN OTHERS THEN
                    UPDATE stg_patch_exp SET row_status='FAILED', error_code='DECRYPT_FAILED'
                     WHERE batch_id = p_batch_id AND row_no = v_row.row_no;
                    v_bad := v_bad + 1;
                END;
            END LOOP;

            -- ทุกแถวพัง = key ผิด/ข้อมูลผิดชุด -> หยุดทั้ง batch ไม่ต้องไล่ chunk ต่อ
            IF v_ok = 0 AND v_bad > 0 THEN
                RAISE EXCEPTION 'KEY_SUSPECT: all % rows failed to decrypt', v_bad;
            END IF;

            UPDATE patch_chunk SET status='DECRYPTED', error_message=NULL, updated_at=now()
             WHERE batch_id = p_batch_id AND chunk_no = v_chunk_no;

            ------------------------------------------------------------------
            -- B) PATCH  (lock -> snapshot Before + log -> update -> scrub)
            ------------------------------------------------------------------
            UPDATE patch_batch SET status='PATCHING', updated_at=now() WHERE batch_id = p_batch_id;

            -- ADJUST: vcactx.card_no = คอลัมน์ PAN ของ vcactx, exp_date = วันหมดอายุ (MMYY)
            PERFORM 1
               FROM vcactx v JOIN dec_patch_exp d ON v.card_no = d.pan
              WHERE d.batch_id = p_batch_id AND d.chunk_no = v_chunk_no AND d.status = 'READY'
                FOR UPDATE OF v;

            INSERT INTO log_patch_exp
                   (batch_id,row_no,pan_hash,pan_masked,exp_date_before,exp_date_after,result,reason)
            SELECT d.batch_id, d.row_no, d.pan_hash, fn_mask_pan(d.pan),
                   v.exp_date, d.new_exp_date,
                   CASE WHEN v.card_no IS NULL                                   THEN 'FAILED'
                        WHEN v.card_status <> 'INACTIVE'                         THEN 'SKIPPED'
                        WHEN v.exp_date = d.new_exp_date                         THEN 'SKIPPED'
                        WHEN v.exp_date <> d.old_exp_date                        THEN 'SKIPPED'
                        WHEN fn_exp_ym(d.new_exp_date) >= fn_exp_ym(v.exp_date)  THEN 'SKIPPED'
                        ELSE 'PATCHED' END,
                   CASE WHEN v.card_no IS NULL                                   THEN 'CARD_NOT_FOUND'
                        WHEN v.card_status <> 'INACTIVE'                         THEN 'NOT_INACTIVE'
                        WHEN v.exp_date = d.new_exp_date                         THEN 'ALREADY_PATCHED'
                        WHEN v.exp_date <> d.old_exp_date                        THEN 'EXP_DRIFT'
                        WHEN fn_exp_ym(d.new_exp_date) >= fn_exp_ym(v.exp_date)  THEN 'NOT_REDUCED'
                        ELSE NULL END
              FROM dec_patch_exp d
              LEFT JOIN vcactx v ON v.card_no = d.pan
             WHERE d.batch_id = p_batch_id AND d.chunk_no = v_chunk_no AND d.status = 'READY'
            ON CONFLICT (batch_id, row_no) DO NOTHING;

            SELECT count(*) INTO v_expected
              FROM log_patch_exp l JOIN dec_patch_exp d ON d.batch_id = l.batch_id AND d.row_no = l.row_no
             WHERE l.batch_id = p_batch_id AND d.chunk_no = v_chunk_no
               AND d.status = 'READY' AND l.result = 'PATCHED';

            UPDATE vcactx v
               SET exp_date = l.exp_date_after, updated_at = now()
              FROM log_patch_exp l
              JOIN dec_patch_exp d ON d.batch_id = l.batch_id AND d.row_no = l.row_no
             WHERE l.batch_id = p_batch_id AND d.chunk_no = v_chunk_no
               AND d.status = 'READY' AND l.result = 'PATCHED'
               AND v.card_no = d.pan AND v.exp_date = l.exp_date_before;
            GET DIAGNOSTICS v_updated = ROW_COUNT;

            IF v_updated <> v_expected THEN
                RAISE EXCEPTION 'PATCH_COUNT_MISMATCH: updated=% expected=%', v_updated, v_expected;
            END IF;

            -- scrub PAN + ปิดสถานะ
            UPDATE dec_patch_exp d
               SET status = l.result, pan = NULL, updated_at = now()
              FROM log_patch_exp l
             WHERE l.batch_id = d.batch_id AND l.row_no = d.row_no
               AND d.batch_id = p_batch_id AND d.chunk_no = v_chunk_no AND d.status = 'READY';

            UPDATE stg_patch_exp s
               SET row_status = CASE WHEN l.result = 'FAILED' THEN 'FAILED' ELSE 'DONE' END,
                   error_code = l.reason
              FROM log_patch_exp l
             WHERE l.batch_id = s.batch_id AND l.row_no = s.row_no
               AND s.batch_id = p_batch_id AND s.chunk_no = v_chunk_no AND s.row_status = 'VALID';

            UPDATE patch_chunk SET status='PATCHED', error_message=NULL, updated_at=now()
             WHERE batch_id = p_batch_id AND chunk_no = v_chunk_no;

        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
            UPDATE patch_chunk SET status='FAILED', error_message=left(v_err,2000), updated_at=now()
             WHERE batch_id = p_batch_id AND chunk_no = v_chunk_no;
            IF v_err LIKE 'KEY_SUSPECT%' THEN v_abort := true; END IF;
        END;

        COMMIT;                                   -- commit ทุก chunk (อยู่นอก block ที่มี EXCEPTION)
        EXIT WHEN v_abort;
    END LOOP;

    -- 3) finalize ------------------------------------------------------------
    SELECT count(*) INTO v_open   FROM patch_chunk WHERE batch_id = p_batch_id AND status <> 'PATCHED';
    SELECT count(*) INTO v_patched FROM log_patch_exp WHERE batch_id = p_batch_id AND result = 'PATCHED';
    SELECT count(*) INTO v_failed FROM stg_patch_exp  WHERE batch_id = p_batch_id AND row_status = 'FAILED';

    v_final := CASE WHEN v_open > 0 AND v_patched = 0 THEN 'FAILED'
                    WHEN v_open > 0 OR v_failed > 0   THEN 'PARTIAL'
                    ELSE 'COMPLETED' END;

    UPDATE patch_batch
       SET rows_patched = v_patched,
           rows_skipped = (SELECT count(*) FROM log_patch_exp WHERE batch_id = p_batch_id AND result = 'SKIPPED'),
           rows_failed  = v_failed,
           status       = v_final,
           error_message = CASE WHEN v_final = 'COMPLETED' THEN NULL
                                ELSE format('chunks_not_patched=%s rows_failed=%s', v_open, v_failed) END,
           finished_at  = now(),
           updated_at   = now()
     WHERE batch_id = p_batch_id;
    COMMIT;

    CALL sp_purge_patch_exp(7);                   -- auto purge STG / LOG เกิน 7 วัน
    COMMIT;
END $$;