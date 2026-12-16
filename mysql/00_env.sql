-- =====================================================================
-- 00_env.sql  (MySQL 8.0+)   DEMO / UAT ONLY
-- สร้าง 3 database: rnp_core (ตาราง vcactx), mock_source (ข้อมูลต้นทางจำลอง), patch_exp (ระบบ patch)
-- ถ้าชื่อซ้ำกับของที่มีอยู่ ให้ค้นหา/แทนที่ชื่อทั้ง 3 ในทุกไฟล์ก่อนรัน
-- =====================================================================
CREATE DATABASE IF NOT EXISTS rnp_core;
CREATE DATABASE IF NOT EXISTS mock_source;
CREATE DATABASE IF NOT EXISTS patch_exp;

CREATE TABLE IF NOT EXISTS rnp_core.vcactx (
    record_id     INT AUTO_INCREMENT PRIMARY KEY,
    customer_id   VARCHAR(20),
    card_id       VARCHAR(20),
    card_no       VARCHAR(19) NOT NULL,
    card_status   VARCHAR(10) NOT NULL,
    exp_date      VARCHAR(4)  NOT NULL,          -- MMYY
    source_system VARCHAR(20),
    created_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY ux_vcactx_card_no (card_no),
    CONSTRAINT ck_vcactx_status CHECK (card_status IN ('ACTIVE','INACTIVE'))
);
