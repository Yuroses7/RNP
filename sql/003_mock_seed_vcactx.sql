
-- =====================================================================
-- 003_mock_seed_vcactx.sql
-- RNP PATCH EXP DATE : MOCK DATA SEED
-- DEMO / UAT ONLY
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- SAFETY CHECK
-- Prevent accidental duplicate loading.
-- ---------------------------------------------------------------------

DO $$
BEGIN
    IF to_regclass('mock_source.mock_dataview') IS NULL THEN
        RAISE EXCEPTION
            'MOCK_SOURCE_NOT_FOUND: run 002_mock_dataview.sql first';
    END IF;

    IF EXISTS (SELECT 1 FROM public.vcactx) THEN
        RAISE EXCEPTION
            'SEED_ABORTED: public.vcactx already contains data';
    END IF;
END;
$$;

-- ---------------------------------------------------------------------
-- LOAD SOURCE DATA INTO VCACTX
-- ---------------------------------------------------------------------

INSERT INTO public.vcactx (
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
    customer_id,
    card_id,
    card_no,
    card_status,
    exp_date,
    source_system,
    created_at,
    updated_at
FROM mock_source.mock_dataview
ORDER BY record_id;

-- ---------------------------------------------------------------------
-- VERIFY
-- ---------------------------------------------------------------------

SELECT
    COUNT(*) AS total_cards,
    COUNT(DISTINCT customer_id) AS total_customers,
    COUNT(*) FILTER (WHERE card_status = 'ACTIVE') AS active_cards,
    COUNT(*) FILTER (WHERE card_status = 'INACTIVE') AS inactive_cards
FROM public.vcactx;

-- ---------------------------------------------------------------------
-- POINTER BEFORE PATCH
-- ---------------------------------------------------------------------

SELECT
    card_status,
    COUNT(*) AS pointer_count
FROM (
    SELECT DISTINCT ON (customer_id)
        customer_id,
        card_status,
        exp_date
    FROM public.vcactx
    ORDER BY
        customer_id,
        SUBSTRING(exp_date, 3, 2)::INT DESC,
        SUBSTRING(exp_date, 1, 2)::INT DESC,
        card_id
) pointer_data
GROUP BY card_status
ORDER BY card_status;

COMMIT;
