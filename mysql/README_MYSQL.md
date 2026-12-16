# Patch EXP Date : MySQL version (DBeaver)

เวอร์ชันนี้ใช้ **MySQL 8.0+** เพื่อสาธิต flow เดียวกับระบบจริง ไม่ใช่ตัวที่จะขึ้น Huawei (ระบบจริงเป็น PostgreSQL/GaussDB ใช้ไฟล์ในโฟลเดอร์ `sql/`)

## Flow
STG (เข้ารหัส) -> `sp_patch_exp_date` -> DEC (decrypt) -> `vcactx` -> LOG -> `v_patch_batch_summary`
- chunk ละ 2,000 แถว, commit ทุก chunk, chunk ที่พลาดรันซ้ำเพื่อทำต่อได้
- `batch_id` ระบุชุดข้อมูล, รันซ้ำ batch ที่เสร็จแล้วจะไม่ทำอะไร
- key ผิด -> หยุดที่ chunk แรก (`KEY_SUSPECT`), PAN ถูกลบ (`NULL`) หลัง patch

## วิธีรันใน DBeaver
1. เปิด connection MySQL แล้วเช็กเวอร์ชัน: `SELECT VERSION();` (ต้อง >= 8.0)
2. ตั้ง **Auto-commit** (ปุ่ม Commit mode บนแถบเครื่องมือ)
3. เปิดไฟล์ทีละไฟล์ กด **Alt+X** (Execute Script) ตามลำดับ

| ไฟล์ | ทำอะไร |
|---|---|
| `00_env.sql` | สร้าง database `rnp_core`, `mock_source`, `patch_exp` และตาราง `vcactx` |
| `01_schema.sql` | ตาราง batch/chunk/STG/DEC/LOG/reject และ view สรุป |
| `02_mock_dataview.sql` | ข้อมูลต้นทางจำลอง 10,000 บัตร |
| `03_seed_vcactx.sql` | คัดลอกเข้า `vcactx` |
| `04_sp_patch_exp_date.sql` | stored procedure ทั้งหมด |
| `05_demo.sql` | demo ครบ flow (ลบและสร้าง `vcactx` ใหม่ ใช้กับ DB ทดสอบเท่านั้น) |

ผลที่ควรได้จาก `05_demo.sql`: `COMPLETED`, patched 7500, pointer ก่อน INACTIVE 2500 -> หลัง ACTIVE 2500, `pan_remaining` = 0, รันซ้ำแล้ว log ไม่เพิ่ม

## ถ้ามีปัญหา
- **error ตอนสร้าง procedure / `DELIMITER`**: เลือกข้อความตั้งแต่ `CREATE PROCEDURE` ถึง `END$$` ทีละ procedure แล้วกด Ctrl+Enter (ลบบรรทัด `DELIMITER` และเปลี่ยน `END$$` เป็น `END`)
- **`CREATE DATABASE` ไม่ได้**: ขอสิทธิ์ หรือสร้าง database เองแล้วแก้ชื่อ 3 ตัวในทุกไฟล์
- **`block_encryption_mode`**: proc ตั้งเป็น `aes-256-cbc` เองในเซสชัน

## ต่างจากระบบจริง
- MySQL ไม่มี HMAC: demo ใช้ `SHA2(key + PAN)` แทน
- ระบบจริง (GaussDB) ต้องเทสแยก โดยเฉพาะฟังก์ชัน decrypt และ COMMIT ใน procedure
- key ใน `05_demo.sql` เป็นค่าตัวอย่าง ห้ามใช้จริง
