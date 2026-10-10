-- ============================================================================
-- 收掉會員個資表的匿名權限（SEC-01 最後一步）
-- 執行位置：Supabase SQL Editor → RUN
--
-- ⚠ 執行前必須已完成：
--   1. tada_auth_roles.sql、tada_public_rpc.sql 已執行
--   2. tada_staff 至少有一位 active 的 admin，且該帳號已實際登入後台成功
--   3. 新版前端已上線（後台與工作人員頁都會先要求登入）
-- 出狀況要還原：執行 tada_auth_lockdown_rollback.sql（立即恢復舊的匿名權限）
--
-- 執行後：
--   tada_members / tada_v_members ← 只有已登入的 admin（全權）與 staff（讀；投票名冊可更新）
--   tada_applications / tada_payments ← admin 全權；匿名「只能新增」（入會申請、繳費回報表單）
--   投票、報到、綁定等 RPC 是 SECURITY DEFINER，不受影響
-- ============================================================================

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM tada_staff WHERE role = 'admin' AND active) THEN
    RAISE EXCEPTION '中止：tada_staff 沒有任何 active 的 admin，收權限後將無人能進後台';
  END IF;
END $$;

-- 刪掉這四張表上「除了登入者 policy 以外」的所有 policy（含 Dashboard 手動建的、名稱不明的）
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN
    SELECT tablename, policyname FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('tada_members', 'tada_v_members', 'tada_applications', 'tada_payments')
      AND policyname NOT IN (
        'members_admin_all', 'members_staff_read',
        'v_members_admin_all', 'v_members_staff_read', 'v_members_staff_update',
        'applications_admin_all', 'payments_admin_all')
  LOOP
    EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename);
    RAISE NOTICE '已移除 %.%', r.tablename, r.policyname;
  END LOOP;
END $$;

ALTER TABLE tada_members      ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_v_members    ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_applications ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_payments     ENABLE ROW LEVEL SECURITY;

-- 公開表單：只能新增，不能讀、不能改
CREATE POLICY applications_public_insert ON tada_applications
  FOR INSERT TO anon, authenticated WITH CHECK (true);
CREATE POLICY payments_public_insert ON tada_payments
  FOR INSERT TO anon, authenticated WITH CHECK (true);

NOTIFY pgrst, 'reload schema';

-- 檢查：四張表各自剩下哪些 policy
SELECT tablename, policyname, cmd, roles
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('tada_members', 'tada_v_members', 'tada_applications', 'tada_payments')
ORDER BY tablename, policyname;
