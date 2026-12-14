-- =====================================================================
-- 000_mock_env.sql  (เฉพาะ DEMO/UAT จำลอง — ของจริงให้ DBA สร้าง role + vcactx เอง)
-- =====================================================================
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='svc_patch_loader') THEN
    CREATE ROLE svc_patch_loader LOGIN;      -- Cloud Run Job: โหลด STG + อ่าน summary
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='svc_patch_runner') THEN
    CREATE ROLE svc_patch_runner LOGIN;      -- ใช้ CALL proc (เห็น PAN ที่ decrypt + update vcactx)
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.vcactx (
    record_id     SERIAL PRIMARY KEY,
    customer_id   VARCHAR(20),
    card_id       VARCHAR(20),
    card_no       VARCHAR(19)  NOT NULL,
    card_status   VARCHAR(10)  NOT NULL CHECK (card_status IN ('ACTIVE','INACTIVE')),
    exp_date      VARCHAR(4)   NOT NULL,      -- MMYY
    source_system VARCHAR(20),
    created_at    TIMESTAMP    NOT NULL DEFAULT now(),
    updated_at    TIMESTAMP    NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_vcactx_card_no ON public.vcactx (card_no);