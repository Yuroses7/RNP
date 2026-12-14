# patch_exp_job  (Cloud Run Job – ส่วนของ Cloud Run Job 6.1–6.3)

Flow: BigQuery (encrypted, จาก Data Platform) → validate → โหลดทีละ 2,000 rows เข้า Huawei `stg_patch_exp`
→ reconcile → `CALL sp_patch_exp_date(batch_id, key)` → อ่าน `v_patch_batch_summary` → ส่งอีเมล

## โครงสร้าง
- `patch_job/main.py`       entrypoint + exit code (0 ok / 1 retry / 3 batch กำลังรันอยู่)
- `patch_job/source.py`     อ่านจาก BigQuery เรียง `ORDER BY pan_hash` (chunk_no คงที่ทุกรอบ)
- `patch_job/validator.py`  เช็ก column / format / `new_exp < old_exp`
- `patch_job/loader.py`     1 chunk = 1 transaction, ข้าม chunk ที่โหลดแล้ว, advisory lock, reconcile
- `patch_job/notifier.py`   อีเมลสรุป
- `sql/001_schema.sql`      DDL ฝั่ง Huawei
- `tests/`                  unit tests (`pytest`)

## Idempotent / Resume
- `batch_id = patch_exp_YYYYMMDD` → Workflow retry หรือ manual re-run ของวันเดียวกันใช้ batch เดิม
- chunk ที่ checksum ตรงและไม่ FAILED จะถูกข้าม ไม่โหลดซ้ำ
- batch ที่ COMPLETED แล้วรันใหม่จะไม่ทำอะไร แค่ส่งสรุป

## Run local
```
pip install -r requirements.txt
cp .env.example .env   # แก้ค่า แล้ว export
python -m pytest
python -m patch_job.main
```

## Deploy (ตัวอย่าง)
```
gcloud run jobs deploy patch-exp-job --source . --region asia-southeast1 \
  --vpc-connector <connector> --vpc-egress all-traffic \
  --service-account <least-privilege-sa> --max-retries 0 --task-timeout 3600 \
  --set-env-vars GCP_PROJECT=...,SOURCE_TABLE=...,HW_DB_HOST=...,SECRET_PROJECT=...
```
`--max-retries 0` เพราะให้ Cloud Workflow เป็นตัวคุม retry

## สมมติฐานที่ต้องยืนยัน
1. Source เป็น BigQuery ที่ column ชื่อ `pan_enc, pan_hash, old_exp_date, new_exp_date[, iv]` (exp format MMYY)
2. DB ฝั่ง Huawei เป็น PostgreSQL-compatible (psycopg2)
3. Proc signature: `sp_patch_exp_date(p_batch_id VARCHAR, p_secret_key TEXT)` (**ยังไม่ได้เขียน**)
   - ระวัง: key ที่ส่งเป็น parameter อาจโผล่ใน DB statement log → ตั้งค่า mask หรือให้ proc ดึง key เองจะปลอดภัยกว่า
