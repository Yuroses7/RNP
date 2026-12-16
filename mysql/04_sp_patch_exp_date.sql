-- =====================================================================
-- 04_sp_patch_exp_date.sql  (MySQL 8.0+)
-- sp_patch_exp_date(batch_id, secret_key_hex64)
--   วนทีละ chunk (commit ทุก chunk) : decrypt STG -> DEC -> เช็ก/patch vcactx -> LOG -> ลบ PAN
--   chunk ไหนพลาด rollback เฉพาะ chunk นั้น แล้วรันซ้ำเพื่อทำต่อได้
-- ต้องรันใน DBeaver โหมด Auto-commit
-- =====================================================================
USE patch_exp;

DROP PROCEDURE IF EXISTS sp_patch_chunk;
DROP PROCEDURE IF EXISTS sp_patch_exp_date;
DROP PROCEDURE IF EXISTS sp_purge_patch_exp;

DELIMITER $$

-- ---------------------------------------------------------------------
-- งานของ 1 chunk (1 transaction)
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_patch_chunk(
    IN  p_batch_id VARCHAR(40),
    IN  p_chunk_no INT,
    IN  p_key      VARBINARY(32),
    OUT p_err      VARCHAR(500)
)
BEGIN
    DECLARE v_ok       INT DEFAULT 0;
    DECLARE v_bad      INT DEFAULT 0;
    DECLARE v_expected INT DEFAULT 0;
    DECLARE v_updated  INT DEFAULT 0;
    DECLARE v_locked   INT DEFAULT 0;
    DECLARE v_failed   INT DEFAULT 0;
    DECLARE v_msg      TEXT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
        ROLLBACK;
        UPDATE patch_chunk
           SET status = 'FAILED', attempt = attempt + 1,
               error_message = LEFT(v_msg, 500), updated_at = NOW()
         WHERE batch_id = p_batch_id AND chunk_no = p_chunk_no;
        COMMIT;
        SET p_err = LEFT(v_msg, 500);
    END;

    SET p_err = NULL;
    SET SESSION block_encryption_mode = 'aes-256-cbc';

    DROP TEMPORARY TABLE IF EXISTS tmp_dec;
    CREATE TEMPORARY TABLE tmp_dec (
        row_no INT NOT NULL PRIMARY KEY,
        pan    VARCHAR(64) NULL,
        ok     TINYINT NOT NULL DEFAULT 0,
        err    VARCHAR(60) NULL
    );

    START TRANSACTION;

    -- A) DECRYPT : แถว NEW / FAILED ของ chunk นี้ (iv NULL = IV ฝัง 16 bytes แรก)
    INSERT INTO tmp_dec (row_no, pan, ok, err)
    SELECT x.row_no, x.pan,
           CASE WHEN x.pan IS NULL OR x.pan NOT REGEXP '^[0-9]{13,19}$' THEN 0
                WHEN x.old_exp IS NULL OR x.old_exp NOT REGEXP '^(0[1-9]|1[0-2])[0-9]{2}$' THEN 0
                WHEN x.new_exp IS NULL OR x.new_exp NOT REGEXP '^(0[1-9]|1[0-2])[0-9]{2}$' THEN 0
                ELSE 1 END,
           CASE WHEN x.pan IS NULL OR x.pan NOT REGEXP '^[0-9]{13,19}$' THEN 'DECRYPT_FAILED'
                WHEN x.old_exp IS NULL OR x.old_exp NOT REGEXP '^(0[1-9]|1[0-2])[0-9]{2}$' THEN 'INVALID_EXP_DATE_FORMAT'
                WHEN x.new_exp IS NULL OR x.new_exp NOT REGEXP '^(0[1-9]|1[0-2])[0-9]{2}$' THEN 'INVALID_EXP_DATE_FORMAT'
                ELSE NULL END
      FROM (
            SELECT y.row_no, y.old_exp, y.new_exp,
                   IF(CONVERT(y.raw USING latin1) REGEXP '^[0-9]{13,19}$', CONVERT(y.raw USING latin1), NULL) AS pan
              FROM (
                    SELECT s.row_no, s.old_exp_date AS old_exp, s.new_exp_date AS new_exp,
                           CASE WHEN COALESCE(LENGTH(s.iv), 16) <> 16 OR LENGTH(s.pan_enc) <= 16 THEN NULL
                                WHEN s.iv IS NULL THEN AES_DECRYPT(SUBSTRING(s.pan_enc, 17), p_key, SUBSTRING(s.pan_enc, 1, 16))
                                ELSE AES_DECRYPT(s.pan_enc, p_key, s.iv)
                           END AS raw
                      FROM stg_patch_exp s
                     WHERE s.batch_id = p_batch_id AND s.chunk_no = p_chunk_no
                       AND s.row_status IN ('NEW', 'FAILED')
                   ) y
           ) x;

    SELECT COALESCE(SUM(ok = 1), 0), COALESCE(SUM(ok = 0), 0) INTO v_ok, v_bad FROM tmp_dec;

    -- ทุกแถวพัง = key ผิด / ข้อมูลผิดชุด -> หยุดทั้ง batch
    IF v_ok = 0 AND v_bad > 0 THEN
        SIGNAL SQLSTATE '45000'
           SET MESSAGE_TEXT = 'KEY_SUSPECT: every row in the chunk failed to decrypt';
    END IF;

    -- แถวที่ decrypt/validate ไม่ผ่าน
    UPDATE stg_patch_exp s JOIN tmp_dec t ON t.row_no = s.row_no
       SET s.row_status = 'FAILED', s.error_code = t.err
     WHERE s.batch_id = p_batch_id AND t.ok = 0;

    DELETE FROM stg_patch_exp_reject
     WHERE batch_id = p_batch_id
       AND row_no IN (SELECT row_no FROM tmp_dec);

    INSERT INTO stg_patch_exp_reject (batch_id, row_no, pan_hash, reason_code, reason_text)
    SELECT p_batch_id, s.row_no, s.pan_hash, 'DECRYPT_FAILED', t.err
      FROM stg_patch_exp s JOIN tmp_dec t ON t.row_no = s.row_no
     WHERE s.batch_id = p_batch_id AND t.ok = 0;

    -- แถวที่ผ่าน -> DEC (READY)
    INSERT INTO dec_patch_exp
           (batch_id, row_no, chunk_no, pan, pan_hash, old_exp_date, new_exp_date, status, error_code, updated_at)
    SELECT p_batch_id, s.row_no, s.chunk_no, t.pan, s.pan_hash, s.old_exp_date, s.new_exp_date, 'READY', NULL, NOW()
      FROM stg_patch_exp s JOIN tmp_dec t ON t.row_no = s.row_no
     WHERE s.batch_id = p_batch_id AND t.ok = 1
    ON DUPLICATE KEY UPDATE
           chunk_no = VALUES(chunk_no), pan = VALUES(pan), pan_hash = VALUES(pan_hash),
           old_exp_date = VALUES(old_exp_date), new_exp_date = VALUES(new_exp_date),
           status = 'READY', error_code = NULL, updated_at = NOW();

    UPDATE stg_patch_exp s JOIN tmp_dec t ON t.row_no = s.row_no
       SET s.row_status = 'VALID', s.error_code = NULL
     WHERE s.batch_id = p_batch_id AND t.ok = 1;

    UPDATE patch_chunk SET status = 'DECRYPTED', error_message = NULL, updated_at = NOW()
     WHERE batch_id = p_batch_id AND chunk_no = p_chunk_no;

    -- B) PATCH : lock บัตร -> บันทึก Before/ผลลง LOG -> UPDATE vcactx
    SELECT COUNT(*) INTO v_locked
      FROM rnp_core.vcactx v JOIN dec_patch_exp d ON v.card_no = d.pan
     WHERE d.batch_id = p_batch_id AND d.chunk_no = p_chunk_no AND d.status = 'READY'
       FOR UPDATE;

    INSERT INTO log_patch_exp
           (batch_id, row_no, pan_hash, pan_masked, exp_date_before, exp_date_after,
            result, reason, patched_by, patched_at)
    SELECT q.batch_id, q.row_no, q.pan_hash,
           CONCAT(REPEAT('*', CHAR_LENGTH(q.pan) - 4), RIGHT(q.pan, 4)),
           q.cur_exp, q.new_exp_date,
           CASE WHEN q.rn > 1                                  THEN 'FAILED'
                WHEN q.v_card IS NULL                          THEN 'FAILED'
                WHEN q.v_status <> 'INACTIVE'                  THEN 'SKIPPED'
                WHEN q.cur_exp <> q.old_exp_date               THEN 'FAILED'
                WHEN CONCAT(SUBSTRING(q.new_exp_date,3,2), SUBSTRING(q.new_exp_date,1,2))
                  >= CONCAT(SUBSTRING(q.old_exp_date,3,2), SUBSTRING(q.old_exp_date,1,2)) THEN 'FAILED'
                ELSE 'PATCHED' END,
           CASE WHEN q.rn > 1                                  THEN 'DUPLICATE_IN_BATCH'
                WHEN q.v_card IS NULL                          THEN 'CARD_NOT_FOUND'
                WHEN q.v_status <> 'INACTIVE'                  THEN 'NOT_INACTIVE'
                WHEN q.cur_exp <> q.old_exp_date               THEN 'OLD_EXP_MISMATCH'
                WHEN CONCAT(SUBSTRING(q.new_exp_date,3,2), SUBSTRING(q.new_exp_date,1,2))
                  >= CONCAT(SUBSTRING(q.old_exp_date,3,2), SUBSTRING(q.old_exp_date,1,2)) THEN 'NEW_EXP_NOT_LOWER'
                ELSE 'INACTIVE_EXP_REDUCED' END,
           CURRENT_USER(), NOW()
      FROM (
            SELECT d.batch_id, d.row_no, d.pan_hash, d.pan, d.old_exp_date, d.new_exp_date,
                   v.card_no AS v_card, v.card_status AS v_status, v.exp_date AS cur_exp,
                   ROW_NUMBER() OVER (PARTITION BY d.pan ORDER BY d.row_no) AS rn
              FROM dec_patch_exp d
              LEFT JOIN rnp_core.vcactx v ON v.card_no = d.pan
             WHERE d.batch_id = p_batch_id AND d.chunk_no = p_chunk_no AND d.status = 'READY'
           ) q
    ON DUPLICATE KEY UPDATE
           pan_masked = VALUES(pan_masked), exp_date_before = VALUES(exp_date_before),
           exp_date_after = VALUES(exp_date_after), result = VALUES(result),
           reason = VALUES(reason), patched_by = VALUES(patched_by), patched_at = NOW();

    SELECT COUNT(*) INTO v_expected
      FROM log_patch_exp l JOIN dec_patch_exp d ON d.batch_id = l.batch_id AND d.row_no = l.row_no
     WHERE l.batch_id = p_batch_id AND d.chunk_no = p_chunk_no
       AND d.status = 'READY' AND l.result = 'PATCHED';

    UPDATE rnp_core.vcactx v
      JOIN dec_patch_exp d ON d.pan = v.card_no
      JOIN log_patch_exp l ON l.batch_id = d.batch_id AND l.row_no = d.row_no
       SET v.exp_date = l.exp_date_after, v.updated_at = NOW()
     WHERE d.batch_id = p_batch_id AND d.chunk_no = p_chunk_no
       AND d.status = 'READY' AND l.result = 'PATCHED'
       AND v.card_status = 'INACTIVE' AND v.exp_date = l.exp_date_before;
    SET v_updated = ROW_COUNT();

    IF v_updated <> v_expected THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'PATCH_COUNT_MISMATCH: updated rows differ from expected';
    END IF;

    -- ลบ PAN + ปิดสถานะ
    UPDATE dec_patch_exp d
      JOIN log_patch_exp l ON l.batch_id = d.batch_id AND l.row_no = d.row_no
       SET d.status = l.result, d.pan = NULL,
           d.error_code = IF(l.result = 'PATCHED', NULL, l.reason), d.updated_at = NOW()
     WHERE d.batch_id = p_batch_id AND d.chunk_no = p_chunk_no AND d.status = 'READY';

    UPDATE stg_patch_exp s
      JOIN log_patch_exp l ON l.batch_id = s.batch_id AND l.row_no = s.row_no
       SET s.row_status = IF(l.result = 'FAILED', 'FAILED', 'DONE'),
           s.error_code = IF(l.result = 'PATCHED', NULL, l.reason)
     WHERE s.batch_id = p_batch_id AND s.chunk_no = p_chunk_no AND s.row_status = 'VALID';

    SELECT COUNT(*) INTO v_failed
      FROM stg_patch_exp
     WHERE batch_id = p_batch_id AND chunk_no = p_chunk_no AND row_status = 'FAILED';

    UPDATE patch_chunk
       SET status = IF(v_failed > 0, 'FAILED', 'PATCHED'), error_message = NULL, updated_at = NOW()
     WHERE batch_id = p_batch_id AND chunk_no = p_chunk_no;

    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_dec;
END$$

-- ---------------------------------------------------------------------
-- ตัวหลัก
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_patch_exp_date(
    IN p_batch_id   VARCHAR(40),
    IN p_secret_key VARCHAR(64)
)
main: BEGIN
    DECLARE v_status  VARCHAR(20);
    DECLARE v_key     VARBINARY(32);
    DECLARE v_chunk   INT;
    DECLARE v_done    INT DEFAULT 0;
    DECLARE v_err     VARCHAR(500);
    DECLARE v_abort   INT DEFAULT 0;
    DECLARE v_lock    INT DEFAULT 0;
    DECLARE v_open    INT DEFAULT 0;
    DECLARE v_patched INT DEFAULT 0;
    DECLARE v_skipped INT DEFAULT 0;
    DECLARE v_failed  INT DEFAULT 0;
    DECLARE v_final   VARCHAR(20);

    DECLARE cur CURSOR FOR
        SELECT chunk_no FROM patch_chunk
         WHERE batch_id = p_batch_id AND status <> 'PATCHED'
         ORDER BY chunk_no;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        DO RELEASE_LOCK(CONCAT('patch_exp_', p_batch_id));
        RESIGNAL;
    END;

    IF p_batch_id IS NULL OR TRIM(p_batch_id) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BATCH_ID_REQUIRED';
    END IF;
    IF p_secret_key IS NULL OR p_secret_key NOT REGEXP '^[0-9A-Fa-f]{64}$' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INVALID_SECRET_KEY: need 64 hex chars (AES-256)';
    END IF;
    SET v_key = UNHEX(p_secret_key);

    -- กันรัน batch เดียวกันพร้อมกัน
    SET v_lock = COALESCE(GET_LOCK(CONCAT('patch_exp_', p_batch_id), 0), 0);
    IF v_lock <> 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BATCH_RUNNING: another session is processing this batch';
    END IF;

    SELECT status INTO v_status FROM patch_batch WHERE batch_id = p_batch_id;
    SET v_done = 0;
    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BATCH_NOT_FOUND';
    END IF;
    IF v_status = 'COMPLETED' THEN
        DO RELEASE_LOCK(CONCAT('patch_exp_', p_batch_id));
        SELECT p_batch_id AS batch_id, 'ALREADY_COMPLETED' AS message;   -- รันซ้ำ = ไม่ทำอะไร
        LEAVE main;
    END IF;
    IF v_status NOT IN ('RECEIVED','DECRYPTING','DECRYPTED','PATCHING','PARTIAL','FAILED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BATCH_STATUS_NOT_ALLOWED';
    END IF;

    UPDATE patch_batch
       SET status = 'PATCHING', error_message = NULL, finished_at = NULL, updated_at = NOW()
     WHERE batch_id = p_batch_id;
    COMMIT;

    OPEN cur;
    chunk_loop: LOOP
        FETCH cur INTO v_chunk;
        IF v_done = 1 THEN LEAVE chunk_loop; END IF;

        CALL sp_patch_chunk(p_batch_id, v_chunk, v_key, v_err);

        IF v_err LIKE 'KEY_SUSPECT%' THEN
            SET v_abort = 1;
            LEAVE chunk_loop;
        END IF;
    END LOOP;
    CLOSE cur;

    SELECT COUNT(*) INTO v_open    FROM patch_chunk WHERE batch_id = p_batch_id AND status <> 'PATCHED';
    SELECT COUNT(*) INTO v_patched FROM log_patch_exp WHERE batch_id = p_batch_id AND result = 'PATCHED';
    SELECT COUNT(*) INTO v_skipped FROM log_patch_exp WHERE batch_id = p_batch_id AND result = 'SKIPPED';
    SELECT COUNT(*) INTO v_failed  FROM stg_patch_exp WHERE batch_id = p_batch_id AND row_status = 'FAILED';

    SET v_final = CASE WHEN v_abort = 1 THEN 'FAILED'
                       WHEN v_open > 0 OR v_failed > 0 THEN 'PARTIAL'
                       ELSE 'COMPLETED' END;

    UPDATE patch_batch
       SET rows_patched = v_patched, rows_skipped = v_skipped, rows_failed = v_failed,
           status = v_final,
           error_message = CASE WHEN v_abort = 1 THEN LEFT(v_err, 500) ELSE NULL END,
           finished_at = NOW(), updated_at = NOW()
     WHERE batch_id = p_batch_id;
    COMMIT;

    DO RELEASE_LOCK(CONCAT('patch_exp_', p_batch_id));

    SELECT * FROM v_patch_batch_summary WHERE batch_id = p_batch_id;
END main$$

-- ---------------------------------------------------------------------
-- Purge : ลบทั้งชุดตามอายุของ batch (COMPLETED/CANCELLED เกิน p_days วัน) + DEC เกิน 1 วัน
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_purge_patch_exp(IN p_days INT)
BEGIN
    DROP TEMPORARY TABLE IF EXISTS tmp_old_batch;
    CREATE TEMPORARY TABLE tmp_old_batch (batch_id VARCHAR(40) PRIMARY KEY);
    INSERT INTO tmp_old_batch
    SELECT batch_id FROM patch_batch
     WHERE started_at < DATE_SUB(NOW(), INTERVAL p_days DAY) AND status IN ('COMPLETED','CANCELLED');

    DELETE FROM dec_patch_exp WHERE updated_at < DATE_SUB(NOW(), INTERVAL 1 DAY);
    DELETE s FROM stg_patch_exp s JOIN tmp_old_batch o ON o.batch_id = s.batch_id;
    DELETE r FROM stg_patch_exp_reject r JOIN tmp_old_batch o ON o.batch_id = r.batch_id;
    DELETE d FROM dec_patch_exp d JOIN tmp_old_batch o ON o.batch_id = d.batch_id;
    DELETE l FROM log_patch_exp l JOIN tmp_old_batch o ON o.batch_id = l.batch_id;
    DELETE c FROM patch_chunk c JOIN tmp_old_batch o ON o.batch_id = c.batch_id;
    DELETE b FROM patch_batch b JOIN tmp_old_batch o ON o.batch_id = b.batch_id;
    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_old_batch;
END$$

DELIMITER ;
