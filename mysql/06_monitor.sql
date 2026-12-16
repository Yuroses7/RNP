-- =====================================================================
-- 06_monitor.sql  (MySQL 8.0+ / DBeaver)
-- query ตรวจสถานะ batch / chunk / แถว และคู่มือ retry เมื่อระบบล่ม
-- รันทีละ query ด้วย Ctrl+Enter (ไม่ต้อง Alt+X) แก้ batch_id ที่บรรทัด SET @b ก่อน
-- =====================================================================
USE patch_exp;
SET @b = 'demo_20261216_0001';

-- 1) ภาพรวมทุก batch (ดูอันนี้ก่อนเสมอ)
SELECT batch_id, status, total_rows_expected, rows_received, rows_patched, rows_skipped, rows_failed,
       chunks_total, chunks_failed, reconcile_ok, started_at, finished_at, error_message
  FROM v_patch_batch_summary
 ORDER BY started_at DESC;

-- 2) สถานะทีละ chunk
SELECT chunk_no, row_count, status, attempt, error_message, updated_at
  FROM patch_chunk WHERE batch_id = @b ORDER BY chunk_no;

-- 3) นับแถวใน STG ตามสถานะ (NEW=ยังไม่ทำ, VALID=ผ่าน decrypt, DONE=เสร็จ, FAILED=พลาด)
SELECT row_status, COUNT(*) AS rows_cnt FROM stg_patch_exp WHERE batch_id = @b GROUP BY row_status;

-- 4) สรุปผลการ patch ตามเหตุผล
SELECT result, reason, COUNT(*) AS rows_cnt FROM log_patch_exp WHERE batch_id = @b GROUP BY result, reason;

-- 5) แถวที่ไม่ได้ PATCHED พร้อมเหตุผล (PAN ถูกปิดบัง)
SELECT row_no, pan_masked, exp_date_before, exp_date_after, result, reason
  FROM log_patch_exp WHERE batch_id = @b AND result <> 'PATCHED' ORDER BY row_no LIMIT 100;

-- 6) แถวที่ decrypt / validate ไม่ผ่าน
SELECT row_no, reason_code, reason_text, created_at
  FROM stg_patch_exp_reject WHERE batch_id = @b ORDER BY row_no LIMIT 100;

-- 7) batch ที่ค้าง (กำลังทำงานแต่ไม่ขยับเกิน 30 นาที = น่าจะล่มกลางทาง)
SELECT batch_id, status, updated_at
  FROM patch_batch
 WHERE status IN ('RECEIVING', 'DECRYPTING', 'PATCHING') AND updated_at < NOW() - INTERVAL 30 MINUTE;

-- 8) จำนวนแถวใน STG ตรงกับที่คาดไว้ไหม (ต่างกัน = โหลดไม่ครบ)
SELECT b.total_rows_expected, COUNT(s.row_no) AS in_stg
  FROM patch_batch b LEFT JOIN stg_patch_exp s ON s.batch_id = b.batch_id
 WHERE b.batch_id = @b GROUP BY b.total_rows_expected;

-- 9) PAN ที่ decrypt แล้วเหลือค้างไหม (batch ที่จบแล้วต้องเป็น 0)
SELECT COUNT(*) AS pan_remaining FROM dec_patch_exp WHERE batch_id = @b AND pan IS NOT NULL;

-- 10) ดูบัตรใบเดียว (แก้เลขบัตร)
SELECT card_no, card_status, exp_date, updated_at FROM rnp_core.vcactx WHERE card_no = '9000000000000002';

-- =====================================================================
-- RETRY เมื่อระบบล่ม  (ใช้ batch_id เดิมเสมอ อย่าสร้าง batch ใหม่ด้วยข้อมูลเดิม)
-- ---------------------------------------------------------------------
-- RECEIVING                   : โหลด STG ไม่เสร็จ -> proc ไม่ยอมรัน ต้องโหลดใหม่ทั้ง batch
-- DECRYPTING / PATCHING ค้าง   : proc ถูกตัดกลางทาง -> CALL ซ้ำ
-- FAILED + KEY_SUSPECT        : key ผิด -> แก้ key แล้ว CALL ซ้ำ
-- PARTIAL (chunk FAILED)      : ดู error_message ของ chunk แก้สาเหตุ แล้ว CALL ซ้ำ
-- PARTIAL (แถว FAILED)        : ตรวจข้อมูลต้นทาง (query 5) แล้ว CALL ซ้ำ จะลองแถวที่พลาดอีกครั้ง
-- BATCH_RUNNING               : มีเซสชันอื่นกำลังรัน รอให้จบ อย่ารันซ้อน
-- COMPLETED                   : ไม่ต้องทำอะไร (CALL ซ้ำจะได้ ALREADY_COMPLETED)
-- SKIPPED (เช่น NOT_INACTIVE)  : เป็นผลสุดท้าย ไม่ถูก retry
-- ---------------------------------------------------------------------
-- SET @key = '<key 64 ตัว hex จาก Secret Manager>';
-- CALL sp_patch_exp_date(@b, @key);
-- Python / Cloud Run:  python -m patch_job.main <batch_id เดิม>
-- =====================================================================