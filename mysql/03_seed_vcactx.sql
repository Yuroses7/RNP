-- =====================================================================
-- 03_seed_vcactx.sql  DEMO ONLY : คัดลอกข้อมูลจำลองเข้า vcactx (ทำเฉพาะตอน vcactx ว่าง)
-- =====================================================================
INSERT INTO rnp_core.vcactx
    (customer_id, card_id, card_no, card_status, exp_date, source_system, created_at, updated_at)
SELECT m.customer_id, m.card_id, m.card_no, m.card_status, m.exp_date, m.source_system, m.created_at, m.updated_at
FROM mock_source.mock_dataview m
WHERE NOT EXISTS (SELECT 1 FROM rnp_core.vcactx)
ORDER BY m.record_id;

SELECT COUNT(*) AS vcactx_rows FROM rnp_core.vcactx;
