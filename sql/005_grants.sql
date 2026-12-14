
-- =====================================================================
-- 005_grants.sql
-- RNP PATCH EXP DATE
-- DEMO / UAT ROLE PERMISSIONS
-- =====================================================================

-- ---------------------------------------------------------------------
-- SCHEMA ACCESS
-- ---------------------------------------------------------------------

GRANT USAGE ON SCHEMA patch_exp
TO svc_patch_loader, svc_patch_runner;

-- ---------------------------------------------------------------------
-- LOADER ROLE
-- Responsible for loading encrypted STG data and batch metadata.
-- ---------------------------------------------------------------------

GRANT SELECT, INSERT, UPDATE
ON patch_exp.patch_batch
TO svc_patch_loader;

GRANT SELECT, INSERT, UPDATE
ON patch_exp.patch_chunk
TO svc_patch_loader;

GRANT SELECT, INSERT, DELETE
ON patch_exp.stg_patch_exp
TO svc_patch_loader;

GRANT SELECT, INSERT, DELETE
ON patch_exp.stg_patch_exp_reject
TO svc_patch_loader;

GRANT SELECT
ON patch_exp.v_patch_batch_summary
TO svc_patch_loader;

GRANT USAGE, SELECT
ON SEQUENCE patch_exp.stg_patch_exp_reject_reject_id_seq
TO svc_patch_loader;

-- Loader must not access decrypted PAN or patch logs.
REVOKE ALL ON patch_exp.dec_patch_exp
FROM svc_patch_loader;

REVOKE ALL ON patch_exp.log_patch_exp
FROM svc_patch_loader;

-- ---------------------------------------------------------------------
-- RUNNER ROLE
-- Current procedures execute with INVOKER privileges.
-- ---------------------------------------------------------------------

GRANT SELECT, INSERT, UPDATE, DELETE
ON ALL TABLES IN SCHEMA patch_exp
TO svc_patch_runner;

GRANT USAGE, SELECT, UPDATE
ON ALL SEQUENCES IN SCHEMA patch_exp
TO svc_patch_runner;

-- Runner can read card data and update only EXP-related columns.
GRANT SELECT
ON public.vcactx
TO svc_patch_runner;

GRANT UPDATE (exp_date, updated_at)
ON public.vcactx
TO svc_patch_runner;

-- ---------------------------------------------------------------------
-- PROCEDURE EXECUTION
-- ---------------------------------------------------------------------

GRANT EXECUTE
ON PROCEDURE patch_exp.sp_patch_exp_date(VARCHAR, TEXT)
TO svc_patch_runner;

GRANT EXECUTE
ON PROCEDURE patch_exp.sp_purge_patch_exp(INT)
TO svc_patch_runner;

-- ---------------------------------------------------------------------
-- VERIFY GRANTS
-- ---------------------------------------------------------------------

SELECT
    grantee,
    table_schema,
    table_name,
    privilege_type
FROM information_schema.role_table_grants
WHERE grantee IN ('svc_patch_loader', 'svc_patch_runner')
  AND table_schema = 'patch_exp'
ORDER BY grantee, table_name, privilege_type;

SELECT
    has_table_privilege(
        'svc_patch_runner',
        'public.vcactx',
        'SELECT'
    ) AS runner_can_read_vcactx,

    has_column_privilege(
        'svc_patch_runner',
        'public.vcactx',
        'exp_date',
        'UPDATE'
    ) AS runner_can_update_exp_date;
