-- =====================================================================
-- 003_grants.sql : รันหลัง 001 + 002
-- 2 role เพราะ proc COMMIT ภายในต้อง SECURITY DEFINER ไม่ได้ ผู้ CALL จึงต้องมีสิทธิ์เอง
--   svc_patch_loader : โหลด STG + อ่าน summary  (ห้ามเห็น PAN ที่ decrypt แล้ว)
--   svc_patch_runner : CALL proc (dec_patch_exp + update vcactx)
-- =====================================================================
GRANT USAGE ON SCHEMA patch_exp TO svc_patch_loader, svc_patch_runner;

-- loader
GRANT INSERT, SELECT, DELETE ON patch_exp.stg_patch_exp, patch_exp.stg_patch_exp_reject TO svc_patch_loader;
GRANT INSERT, SELECT         ON patch_exp.patch_chunk                                   TO svc_patch_loader;
GRANT INSERT, SELECT, UPDATE ON patch_exp.patch_batch                                   TO svc_patch_loader;
GRANT SELECT                 ON patch_exp.v_patch_batch_summary                         TO svc_patch_loader;
GRANT USAGE ON SEQUENCE patch_exp.stg_patch_exp_reject_reject_id_seq                    TO svc_patch_loader;
REVOKE ALL ON patch_exp.dec_patch_exp, patch_exp.log_patch_exp FROM svc_patch_loader;

-- runner
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA patch_exp TO svc_patch_runner;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA patch_exp                       TO svc_patch_runner;
GRANT SELECT, UPDATE (exp_date, updated_at) ON public.vcactx           TO svc_patch_runner;
GRANT EXECUTE ON PROCEDURE patch_exp.sp_patch_exp_date(VARCHAR, TEXT),
                           patch_exp.sp_purge_patch_exp(INT)           TO svc_patch_runner;