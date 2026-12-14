-- DEMO (ข้อมูล mock) : รันหลัง 001 และ 002_demo ด้วย psql บนฐานข้อมูลเปล่าสำหรับเทสเท่านั้น
\set key '0000000000000000000000000000000000000000000000000000000000000001'
SET search_path = patch_exp, public;

\set ON_ERROR_STOP on
CREATE TABLE public.vcactx (
  record_id int PRIMARY KEY, customer_id varchar(20), card_id varchar(20), card_no varchar(19) UNIQUE,
  card_status varchar(10), exp_date varchar(4), source_system varchar(20), created_at timestamp, updated_at timestamp);
INSERT INTO public.vcactx VALUES
 (1,'CUST0000001','CARD0000000001','9000000000000001','ACTIVE'  ,'0827','CORE_BANKING','2026-12-01 08:00:37','2026-12-14 08:00:02'),
 (2,'CUST0000001','CARD0000000002','9000000000000002','INACTIVE','0429','CORE_BANKING','2026-12-01 08:01:14','2026-12-14 08:00:04'),
 (3,'CUST0000001','CARD0000000003','9000000000000003','INACTIVE','0829','CORE_BANKING','2026-12-01 08:01:51','2026-12-14 08:00:06'),
 (4,'CUST0000001','CARD0000000004','9000000000000004','INACTIVE','1230','CORE_BANKING','2026-12-01 08:02:28','2026-12-14 08:00:08');

\echo '=== 0) ก่อน patch'
SELECT record_id, card_no, card_status, exp_date FROM public.vcactx ORDER BY record_id;

-- 1) รับ batch เข้า STG (เข้ารหัส) : สมมติให้ exp ใหม่ = 0727
INSERT INTO patch_batch(batch_id,source_run_date,status,total_rows_expected,total_chunks_expected,rows_received,rows_valid)
VALUES ('DEMO_001',current_date,'RECEIVED',3,1,3,3);
INSERT INTO patch_chunk(batch_id,chunk_no,row_count) VALUES ('DEMO_001',1,3);
INSERT INTO stg_patch_exp(batch_id,chunk_no,row_no,pan_enc,pan_hash,old_exp_date,new_exp_date,row_status)
SELECT 'DEMO_001',1,v.record_id-1,
       x.iv || encrypt_iv(convert_to(v.card_no,'UTF8'), decode(:'key','hex'), x.iv, 'aes-cbc/pad:pkcs'),
       encode(hmac(v.card_no,'demo-hmac','sha256'),'hex'), v.exp_date, '0727', 'VALID'
  FROM public.vcactx v CROSS JOIN LATERAL (SELECT gen_random_bytes(16) AS iv, v.record_id) x
 WHERE v.card_status='INACTIVE';

\echo '=== 1) ข้อมูลใน STG (PAN ถูกเข้ารหัส)'
SELECT batch_id, chunk_no, row_no, left(encode(pan_enc,'hex'),24)||'...' AS pan_enc, old_exp_date, new_exp_date, row_status FROM stg_patch_exp ORDER BY row_no;

\echo '=== 2) decrypt + patch'
CALL sp_patch_exp_date('DEMO_001', :'key');

\echo '=== 3) หลัง patch'
SELECT record_id, card_no, card_status, exp_date FROM public.vcactx ORDER BY record_id;
\echo '=== 4) LOG before/after'
SELECT row_no, pan_masked, exp_date_before, exp_date_after, result FROM log_patch_exp ORDER BY row_no;
\echo '=== 5) summary สำหรับส่ง e-mail'
SELECT batch_id, status, rows_received, rows_patched, rows_skipped, rows_failed, chunks_total, reconcile_ok FROM v_patch_batch_summary;