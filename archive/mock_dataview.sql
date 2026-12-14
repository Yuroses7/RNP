
-- ============================================================
-- RNP PATCH EXP DATE : MOCK DATAVIEW
-- 2,500 Customers / 10,000 Cards
-- 1 ACTIVE + 3 INACTIVE per customer
--
-- BEFORE PATCH:
-- INACTIVE cards have later EXP than ACTIVE card.
--
-- AFTER PATCH:
-- INACTIVE EXP will be reduced below ACTIVE EXP.
-- ============================================================

CREATE SCHEMA IF NOT EXISTS mock_source;

DROP TABLE IF EXISTS mock_source.mock_dataview;

CREATE TABLE mock_source.mock_dataview (
    record_id       BIGINT PRIMARY KEY,
    customer_id     VARCHAR(30) NOT NULL,
    card_id         VARCHAR(30) NOT NULL UNIQUE,
    card_no         VARCHAR(19) NOT NULL,
    card_status     VARCHAR(20) NOT NULL,
    exp_date        VARCHAR(4) NOT NULL,
    source_system   VARCHAR(30) NOT NULL,
    created_at      TIMESTAMP NOT NULL,
    updated_at      TIMESTAMP NOT NULL
);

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
        -- ACTIVE: varied expiry dates, 2027-2028
        WHEN card_sequence = 1 THEN
            TO_CHAR(
                DATE '2027-01-01'
                + ((customer_no * 7) % 24) * INTERVAL '1 month',
                'MMYY'
            )

        -- INACTIVE: all later than ACTIVE
        WHEN card_sequence = 2 THEN
            TO_CHAR(
                DATE '2029-01-01'
                + ((customer_no * 3) % 12) * INTERVAL '1 month',
                'MMYY'
            )

        WHEN card_sequence = 3 THEN
            TO_CHAR(
                DATE '2029-01-01'
                + ((customer_no * 5 + 2) % 12) * INTERVAL '1 month',
                'MMYY'
            )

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
) AS generated;

-- ============================================================
-- VERIFY
-- ============================================================

-- Total cards
SELECT COUNT(*) AS total_cards
FROM mock_source.mock_dataview;

-- Status distribution
SELECT card_status, COUNT(*) AS total
FROM mock_source.mock_dataview
GROUP BY card_status
ORDER BY card_status;

-- Customer count
SELECT COUNT(DISTINCT customer_id) AS total_customers
FROM mock_source.mock_dataview;

-- Pointer before patch
SELECT card_status, COUNT(*) AS pointer_count
FROM (
    SELECT DISTINCT ON (customer_id)
        customer_id,
        card_status
    FROM mock_source.mock_dataview
    ORDER BY customer_id, exp_date DESC, card_id
) p
GROUP BY card_status;

-- Sample customer
SELECT *
FROM mock_source.mock_dataview
WHERE customer_id = 'CUST0000001'
ORDER BY exp_date DESC;

