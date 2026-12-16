-- =====================================================================
-- 02_mock_dataview.sql  (MySQL 8.0+)   DEMO ONLY
-- 2,500 ลูกค้า / 10,000 บัตร  (1 ACTIVE + 3 INACTIVE ต่อลูกค้า)
-- =====================================================================
USE mock_source;

DROP TABLE IF EXISTS mock_dataview;
CREATE TABLE mock_dataview (
    record_id     BIGINT PRIMARY KEY,
    customer_id   VARCHAR(30) NOT NULL,
    card_id       VARCHAR(30) NOT NULL,
    card_no       VARCHAR(19) NOT NULL,
    card_status   VARCHAR(10) NOT NULL,
    exp_date      VARCHAR(4)  NOT NULL,
    source_system VARCHAR(30) NOT NULL,
    created_at    DATETIME NOT NULL,
    updated_at    DATETIME NOT NULL,
    UNIQUE KEY ux_mock_card_id (card_id),
    UNIQUE KEY ux_mock_card_no (card_no),
    CONSTRAINT ck_mock_status CHECK (card_status IN ('ACTIVE','INACTIVE')),
    CONSTRAINT ck_mock_exp CHECK (exp_date REGEXP '^(0[1-9]|1[0-2])[0-9]{2}$')
);

SET SESSION cte_max_recursion_depth = 20000;

INSERT INTO mock_dataview
    (record_id, customer_id, card_id, card_no, card_status, exp_date, source_system, created_at, updated_at)
WITH RECURSIVE seq (g) AS (
    SELECT 1 UNION ALL SELECT g + 1 FROM seq WHERE g < 10000
)
SELECT g,
       CONCAT('CUST', LPAD(cn, 7, '0')),
       CONCAT('CARD', LPAD(g, 10, '0')),
       CAST(9000000000000000 + g AS CHAR),
       CASE WHEN cs = 1 THEN 'ACTIVE' ELSE 'INACTIVE' END,
       CASE cs
         WHEN 1 THEN DATE_FORMAT(DATE_ADD('2027-01-01', INTERVAL ((cn * 7) MOD 24) MONTH), '%m%y')
         WHEN 2 THEN DATE_FORMAT(DATE_ADD('2029-01-01', INTERVAL ((cn * 3) MOD 12) MONTH), '%m%y')
         WHEN 3 THEN DATE_FORMAT(DATE_ADD('2029-01-01', INTERVAL ((cn * 5 + 2) MOD 12) MONTH), '%m%y')
         ELSE        DATE_FORMAT(DATE_ADD('2030-01-01', INTERVAL ((cn * 7 + 4) MOD 12) MONTH), '%m%y')
       END,
       CASE cn MOD 3 WHEN 0 THEN 'CARD_SYSTEM' WHEN 1 THEN 'CORE_BANKING' ELSE 'CARD_PLATFORM' END,
       DATE_ADD('2026-12-01 08:00:00', INTERVAL g * 37 SECOND),
       DATE_ADD('2026-12-14 08:00:00', INTERVAL g * 2 SECOND)
FROM (SELECT g, ((g - 1) DIV 4) + 1 AS cn, ((g - 1) MOD 4) + 1 AS cs FROM seq) t;

SELECT COUNT(*) AS total_cards, COUNT(DISTINCT customer_id) AS total_customers,
       SUM(card_status = 'ACTIVE') AS active_cards, SUM(card_status = 'INACTIVE') AS inactive_cards
FROM mock_dataview;
