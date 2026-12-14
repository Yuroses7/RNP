-- =====================================================================
-- 004_demo.sql : demo การ patch (รันด้วย psql, สิทธิ์ superuser/owner)
--   psql -U postgres -f 004_demo.sql
-- จำลองสิ่งที่ Cloud Run Job ทำ: เข้ารหัส PAN แล้วโหลดเข้า STG จากนั้น CALL proc
-- =====================================================================
\set ON_ERROR_STOP on
\pset null '(null)'
SET search_path = patch_exp, public;

\set demo_key '''00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'''
\set batch    '''demo_20261214_1300'''

-- 0) reset + seed vcactx (ข้อมูล mock)
DELETE FROM log_patch_exp WHERE batch_id = :batch;
DELETE FROM dec_patch_exp WHERE batch_id = :batch;
DELETE FROM stg_patch_exp WHERE batch_id = :batch;
DELETE FROM patch_chunk   WHERE batch_id = :batch;
DELETE FROM patch_batch   WHERE batch_id = :batch;
TRUNCATE public.vcactx RESTART IDENTITY;
INSERT INTO public.vcactx (customer_id,card_id,card_no,card_status,exp_date,source_system,created_at,updated_at) VALUES
 ('CUST0000001','CARD0000000001','9000000000000001','ACTIVE'  ,'0827','CORE_BANKING','2026-12-01 08:00:37','2026-12-14 08:00:02'),
 ('CUST0000001','CARD0000000002','9000000000000002','INACTIVE','0429','CORE_BANKING','2026-12-01 08:01:14','2026-12-14 08:00:04'),
 ('CUST0000001','CARD0000000003','9000000000000003','INACTIVE','0829','CORE_BANKING','2026-12-01 08:01:51','2026-12-14 08:00:06'),
 ('CUST0000001','CARD0000000004','9000000000000004','INACTIVE','1230','CORE_BANKING','2026-12-01 08:02:28','2026-12-14 08:00:08');

\echo '=== 1) vcactx BEFORE ==='
SELECT record_id, card_no, card_status, exp_date FROM public.vcactx ORDER BY record_id;

-- 2) โหลดเข้า STG (เข้ารหัส AES-256-CBC, IV 16 bytes ฝังหน้า ciphertext, hash = HMAC-SHA256)
--    ทุกใบได้ exp ใหม่ = 0727 (ต่ำกว่า ACTIVE 0827) / ใส่บัตร ACTIVE ไปด้วยเพื่อพิสูจน์ว่าไม่ถูกแตะ
INSERT INTO patch_batch (batch_id, source_run_date, status, total_rows_expected, total_chunks_expected,
                         rows_received, rows_valid, key_version)
VALUES (:batch, DATE '2026-12-14', 'RECEIVED', 4, 1, 4, 4, 'v1');

INSERT INTO patch_chunk (batch_id, chunk_no, row_count) VALUES (:batch, 1, 4);

INSERT INTO stg_patch_exp (batch_id, chunk_no, row_no, pan_enc, pan_hash, old_exp_date, new_exp_date, row_status)
SELECT :batch, 1, t.row_no,
       iv || encrypt_iv(convert_to(t.pan,'UTF8'), decode(:demo_key,'hex'), iv, 'aes-cbc/pad:pkcs'),
       encode(hmac(convert_to(t.pan,'UTF8'), decode(:demo_key,'hex'), 'sha256'),'hex'),
       t.old_exp, '0727', 'VALID'
FROM (VALUES (1,'9000000000000001','0827'),
             (2,'9000000000000002','0429'),
             (3,'9000000000000003','0829'),
             (4,'9000000000000004','1230')) AS t(row_no, pan, old_exp)
CROSS JOIN LATERAL (SELECT gen_random_bytes(16) AS iv WHERE t.row_no > 0) x;   -- IV สุ่มใหม่ทุกแถว

\echo '=== 2) STG (เข้ารหัสแล้ว อ่านไม่ออก) ==='
SELECT row_no, left(encode(pan_enc,'hex'),24)||'...' AS pan_enc, old_exp_date, new_exp_date, row_status
  FROM stg_patch_exp WHERE batch_id = :batch ORDER BY row_no;

-- 3) CALL proc
CALL sp_patch_exp_date(:batch, :demo_key);

\echo '=== 3) LOG (Before / After) ==='
SELECT row_no, pan_masked, exp_date_before AS before, exp_date_after AS after, result, reason
  FROM log_patch_exp WHERE batch_id = :batch ORDER BY row_no;

\echo '=== 4) vcactx AFTER ==='
SELECT record_id, card_no, card_status, exp_date, updated_at FROM public.vcactx ORDER BY record_id;

\echo '=== 5) DEC: PAN ต้องถูก scrub เป็น NULL ==='
SELECT row_no, pan, status FROM dec_patch_exp WHERE batch_id = :batch ORDER BY row_no;

\echo '=== 6) SUMMARY (ไว้ส่ง e-mail) ==='
SELECT batch_id, status, total_rows_expected, rows_received, rows_patched, rows_skipped, rows_failed, reconcile_ok
  FROM v_patch_batch_summary WHERE batch_id = :batch;

-- 4) รันซ้ำ batch เดิม: ต้องไม่ทำอะไร (idempotent)
CALL sp_patch_exp_date(:batch, :demo_key);
\echo '=== 7) หลังรันซ้ำ: log ยังมี 4 แถว ไม่เพิ่ม ==='
SELECT count(*) AS log_rows FROM log_patch_exp WHERE batch_id = :batch;