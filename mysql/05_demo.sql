-- =====================================================================
-- 05_demo.sql  (MySQL 8.0+ / DBeaver)   DEMO / UAT ONLY
-- รันทั้งไฟล์ด้วย Alt+X (Execute Script) ใน DBeaver โหมด Auto-commit
-- ต้องรัน 00 -> 04 มาก่อน  แต่ละผลลัพธ์จะขึ้นเป็นแท็บแยก
-- ** ไฟล์นี้ลบและสร้างข้อมูลใน rnp_core.vcactx ใหม่ ใช้กับ database ทดสอบเท่านั้น **
-- =====================================================================
USE patch_exp;

SET @batch_id   = 'demo_20261216_0001';
SET @secret_key = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';   -- key ตัวอย่าง ห้ามใช้จริง
SET SESSION block_encryption_mode = 'aes-256-cbc';

-- 1) รีเซ็ต batch เดิมของ demo และรีเซ็ต vcactx จากข้อมูลต้นทาง
DELETE FROM log_patch_exp          WHERE batch_id = @batch_id;
DELETE FROM dec_patch_exp          WHERE batch_id = @batch_id;
DELETE FROM stg_patch_exp_reject   WHERE batch_id = @batch_id;
DELETE FROM stg_patch_exp          WHERE batch_id = @batch_id;
DELETE FROM patch_chunk            WHERE batch_id = @batch_id;
DELETE FROM patch_batch            WHERE batch_id = @batch_id;

DELETE FROM rnp_core.vcactx;
INSERT INTO rnp_core.vcactx (customer_id, card_id, card_no, card_status, exp_date, source_system, created_at, updated_at)
SELECT customer_id, card_id, card_no, card_status, exp_date, source_system, created_at, updated_at
  FROM mock_source.mock_dataview ORDER BY record_id;

-- 2) เตรียมแถวที่จะ patch: บัตร INACTIVE ของแต่ละลูกค้า ตั้งวันใหม่ = วันหมดอายุบัตร ACTIVE - 1 เดือน
DROP TEMPORARY TABLE IF EXISTS demo_patch_rows;
CREATE TEMPORARY TABLE demo_patch_rows AS
SELECT ROW_NUMBER() OVER (ORDER BY i.customer_id, i.card_id) AS row_no,
       i.customer_id, i.card_id, i.card_no,
       i.exp_date AS old_exp_date,
       DATE_FORMAT(DATE_SUB(STR_TO_DATE(CONCAT('01', a.exp_date), '%d%m%y'), INTERVAL 1 MONTH), '%m%y') AS new_exp_date
  FROM rnp_core.vcactx i
  JOIN rnp_core.vcactx a ON a.customer_id = i.customer_id AND a.card_status = 'ACTIVE'
 WHERE i.card_status = 'INACTIVE';

ALTER TABLE demo_patch_rows ADD COLUMN chunk_no INT, ADD COLUMN iv VARBINARY(16);
UPDATE demo_patch_rows SET chunk_no = ((row_no - 1) DIV 2000) + 1, iv = RANDOM_BYTES(16);

-- 3) สร้าง batch + chunk (ทำแทน Cloud Run Job)
INSERT INTO patch_batch (batch_id, source_run_date, status, total_rows_expected, total_chunks_expected,
                         rows_received, rows_valid, key_version)
SELECT @batch_id, CURDATE(), 'RECEIVED', COUNT(*), MAX(chunk_no), COUNT(*), COUNT(*), 'DEMO_AES256_V1'
  FROM demo_patch_rows;

INSERT INTO patch_chunk (batch_id, chunk_no, row_count, status, attempt)
SELECT @batch_id, chunk_no, COUNT(*), 'LOADED', 0
  FROM demo_patch_rows GROUP BY chunk_no;

-- 4) เข้ารหัส PAN (AES-256-CBC, IV แยกคอลัมน์) แล้วโหลดเข้า STG  (ทำแทนฝั่ง Data Platform)
INSERT INTO stg_patch_exp (batch_id, chunk_no, row_no, pan_enc, pan_hash, iv, old_exp_date, new_exp_date, row_status)
SELECT @batch_id, chunk_no, row_no,
       AES_ENCRYPT(card_no, UNHEX(@secret_key), iv),
       SHA2(CONCAT(@secret_key, card_no), 256),
       iv, old_exp_date, new_exp_date, 'NEW'
  FROM demo_patch_rows;

-- ---------------------------------------------------------------------
SELECT 'BEFORE PATCH: batch' AS step;
SELECT batch_id, status, total_rows_expected, total_chunks_expected, rows_received
  FROM patch_batch WHERE batch_id = @batch_id;

SELECT 'BEFORE PATCH: chunks' AS step;
SELECT chunk_no, row_count, status FROM patch_chunk WHERE batch_id = @batch_id ORDER BY chunk_no;

SELECT 'BEFORE PATCH: STG (PAN ถูกเข้ารหัส)' AS step;
SELECT row_no, chunk_no, LEFT(HEX(pan_enc), 24) AS pan_enc_hex, old_exp_date, new_exp_date, row_status
  FROM stg_patch_exp WHERE batch_id = @batch_id ORDER BY row_no LIMIT 5;

SELECT 'BEFORE PATCH: pointer (บัตรที่หมดอายุไกลสุดของลูกค้า) แยกตามสถานะ' AS step;
SELECT card_status, COUNT(*) AS pointer_count
  FROM (SELECT customer_id, card_status,
               ROW_NUMBER() OVER (PARTITION BY customer_id
                                  ORDER BY SUBSTRING(exp_date,3,2) DESC, SUBSTRING(exp_date,1,2) DESC, card_id) AS rn
          FROM rnp_core.vcactx) p
 WHERE rn = 1 GROUP BY card_status;

-- ---------------------------------------------------------------------
-- 5) รัน patch  (ผลสรุป batch จะขึ้นเป็นแท็บสุดท้ายของคำสั่ง CALL)
CALL sp_patch_exp_date(@batch_id, @secret_key);
-- ---------------------------------------------------------------------

SELECT 'AFTER PATCH: log summary' AS step;
SELECT result, reason, COUNT(*) AS total_rows
  FROM log_patch_exp WHERE batch_id = @batch_id GROUP BY result, reason;

SELECT 'AFTER PATCH: pointer' AS step;
SELECT card_status, COUNT(*) AS pointer_count
  FROM (SELECT customer_id, card_status,
               ROW_NUMBER() OVER (PARTITION BY customer_id
                                  ORDER BY SUBSTRING(exp_date,3,2) DESC, SUBSTRING(exp_date,1,2) DESC, card_id) AS rn
          FROM rnp_core.vcactx) p
 WHERE rn = 1 GROUP BY card_status;

SELECT 'AFTER PATCH: ตัวอย่างลูกค้า CUST0000001' AS step;
SELECT customer_id, card_id, card_status, exp_date, source_system
  FROM rnp_core.vcactx WHERE customer_id = 'CUST0000001'
 ORDER BY SUBSTRING(exp_date,3,2) DESC, SUBSTRING(exp_date,1,2) DESC, card_id;

SELECT 'AFTER PATCH: before/after ใน LOG' AS step;
SELECT row_no, pan_masked, exp_date_before, exp_date_after, result, reason
  FROM log_patch_exp WHERE batch_id = @batch_id ORDER BY row_no LIMIT 5;

SELECT 'PAN SCRUBBING CHECK' AS step;
SELECT COUNT(*) AS total_dec_rows, SUM(pan IS NULL) AS pan_scrubbed, SUM(pan IS NOT NULL) AS pan_remaining
  FROM dec_patch_exp WHERE batch_id = @batch_id;

-- 6) เทสรันซ้ำ: batch ที่ COMPLETED แล้ว ต้องไม่ patch ซ้ำและไม่เพิ่ม log
SELECT 'IDEMPOTENCY: log ก่อนรันซ้ำ' AS step, COUNT(*) AS log_count FROM log_patch_exp WHERE batch_id = @batch_id;
CALL sp_patch_exp_date(@batch_id, @secret_key);
SELECT 'IDEMPOTENCY: log หลังรันซ้ำ' AS step, COUNT(*) AS log_count FROM log_patch_exp WHERE batch_id = @batch_id;

SELECT 'DEMO FINISHED' AS step;
