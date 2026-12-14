
-- =====================================================================
-- 002_mock_dataview.sql
-- RNP PATCH EXP DATE : MOCK SOURCE DATAVIEW
-- 2,500 Customers / 10,000 Cards
-- 1 ACTIVE + 3 INACTIVE per customer
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS mock_source;

DROP TABLE IF EXISTS mock_source.mock_dataview;

CREATE TABLE mock_source.mock_dataview (
    record_id       BIGINT PRIMARY KEY,
    customer_id     VARCHAR(30) NOT NULL,
    card_id         VARCHAR(30) NOT NULL UNIQUE,
    card_no         VARCHAR(19) NOT NULL UNIQUE,
    card_status     VARCHAR(10) NOT NULL,
    exp_date        VARCHAR(4) NOT NULL,
    source_system   VARCHAR(30) NOT NULL,
    created_at      TIMESTAMP NOT NULL,
    updated_at      TIMESTAMP NOT NULL,

    CONSTRAINT ck_mock_card_status
        CHECK (card_status IN ('ACTIVE', 'INACTIVE')),

    CONSTRAINT ck_mock_exp_format
        CHECK (exp_date ~ '^(0[1-9]|1[0-2])[0-9]{2}$')
);

-- ---------------------------------------------------------------------
-- GENERATE 10,000 MOCK CARDS
-- ---------------------------------------------------------------------

INSERT INTO mock_source.mock_dataview (
    record_id,
    customer_id,
    card_id,
    card_no,
    card_status,
    exp_date,
    source_system,
    created_at,
    updated_at
)
SELECT
    g,

    'CUST' || LPAD(customer_no::TEXT, 7, '0'),

    'CARD' || LPAD(g::TEXT, 10, '0'),

    (9000000000000000::BIGINT + g)::TEXT,

    CASE
        WHEN card_sequence = 1 THEN 'ACTIVE'
        ELSE 'INACTIVE'
    END,

    CASE
        -- ACTIVE: 2027-2028
        WHEN card_sequence = 1 THEN
            TO_CHAR(
                DATE '2027-01-01'
                + ((customer_no * 7) % 24) * INTERVAL '1 month',
                'MMYY'
            )

        -- INACTIVE: 2029
        WHEN card_sequence = 2 THEN
            TO_CHAR(
                DATE '2029-01-01'
                + ((customer_no * 3) % 12) * INTERVAL '1 month',
                'MMYY'
            )

        -- INACTIVE: 2029
        WHEN card_sequence = 3 THEN
            TO_CHAR(
                DATE '2029-01-01'
                + ((customer_no * 5 + 2) % 12) * INTERVAL '1 month',
                'MMYY'
            )

        -- INACTIVE: 2030
        WHEN card_sequence = 4 THEN
            TO_CHAR(
                DATE '2030-01-01'
                + ((customer_no * 7 + 4) % 12) * INTERVAL '1 month',
                'MMYY'
            )
    END,

    CASE
        WHEN customer_no % 3 = 0 THEN 'CARD_SYSTEM'
        WHEN customer_no % 3 = 1 THEN 'CORE_BANKING'
        ELSE 'CARD_PLATFORM'
    END,

    TIMESTAMP '2026-12-01 08:00:00'
        + (g * INTERVAL '37 seconds'),

    TIMESTAMP '2026-12-14 08:00:00'
        + (g * INTERVAL '2 seconds')

FROM (
    SELECT
        g,
        ((g - 1) / 4 + 1) AS customer_no,
        ((g - 1) % 4 + 1) AS card_sequence
    FROM generate_series(1, 10000) AS g
) generated;

-- ---------------------------------------------------------------------
-- VERIFY SOURCE DATA
-- ---------------------------------------------------------------------

SELECT
    COUNT(*) AS total_cards,
    COUNT(DISTINCT customer_id) AS total_customers,
    COUNT(*) FILTER (WHERE card_status = 'ACTIVE') AS active_cards,
    COUNT(*) FILTER (WHERE card_status = 'INACTIVE') AS inactive_cards
FROM mock_source.mock_dataview;

-- ---------------------------------------------------------------------
-- POINTER BEFORE PATCH
-- Use YYMM ordering, not raw MMYY text ordering.
-- ---------------------------------------------------------------------

SELECT
    card_status,
    COUNT(*) AS pointer_count
FROM (
    SELECT DISTINCT ON (customer_id)
        customer_id,
        card_status,
        exp_date
    FROM mock_source.mock_dataview
    ORDER BY
        customer_id,
        SUBSTRING(exp_date, 3, 2)::INT DESC,
        SUBSTRING(exp_date, 1, 2)::INT DESC,
        card_id
) pointer_data
GROUP BY card_status
ORDER BY card_status;

-- ---------------------------------------------------------------------
-- SAMPLE CUSTOMER
-- ---------------------------------------------------------------------

SELECT
    customer_id,
    card_id,
    card_no,
    card_status,
    exp_date,
    source_system
FROM mock_source.mock_dataview
WHERE customer_id = 'CUST0000001'
ORDER BY
    SUBSTRING(exp_date, 3, 2)::INT DESC,
    SUBSTRING(exp_date, 1, 2)::INT DESC,
    card_id;
