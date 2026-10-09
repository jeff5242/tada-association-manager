-- ============================================================================
-- 後台登入與角色（SEC-01／SEC-02 第一階段：只新增，不影響現有頁面）
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
-- 角色：
--   admin ＝ 後台全部功能（會員名冊、入會審核、繳費、發信…）
--   staff ＝ 現場工具（報到、服務台、開票、桌次），看不到入會申請與繳費
-- 身分來源：Supabase Auth 登入後 JWT 裡的 email（Google 或 Email＋密碼皆可）。
-- 名單在 tada_staff，停用某人＝ active=false，不必刪帳號。
--
-- 本檔只「加」已登入者的 policy；舊的匿名 policy 仍在，所以現有頁面照常運作。
-- 等所有頁面都改成帶登入權杖後，才跑 tada_auth_lockdown.sql 把匿名權限收掉。
-- ============================================================================

CREATE TABLE IF NOT EXISTS tada_staff (
  email      TEXT PRIMARY KEY CHECK (email = lower(email)),
  role       TEXT NOT NULL CHECK (role IN ('admin', 'staff')),
  name       TEXT,
  active     BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE tada_staff ENABLE ROW LEVEL SECURITY;

-- 目前登入者的角色；未登入或不在名單 → NULL
CREATE OR REPLACE FUNCTION tada_my_role()
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT role FROM tada_staff
  WHERE email = lower(coalesce(auth.jwt() ->> 'email', ''))
    AND active
$$;

CREATE OR REPLACE FUNCTION tada_is_admin()
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$ SELECT coalesce(tada_my_role() = 'admin', FALSE) $$;

CREATE OR REPLACE FUNCTION tada_is_staff()   -- staff 或 admin
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$ SELECT coalesce(tada_my_role() IN ('admin', 'staff'), FALSE) $$;

REVOKE ALL ON FUNCTION tada_my_role(), tada_is_admin(), tada_is_staff() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION tada_my_role(), tada_is_admin(), tada_is_staff() TO anon, authenticated;

-- 名單本身：只有 admin 能看、能改
DROP POLICY IF EXISTS staff_admin_all ON tada_staff;
CREATE POLICY staff_admin_all ON tada_staff
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());

-- ── 已登入者的權限（與舊匿名 policy 並存，現在加不會壞任何東西）──────────

-- 會員名冊：admin 全權；staff 唯讀（報到、服務台、桌次要查姓名）
DROP POLICY IF EXISTS members_admin_all ON tada_members;
CREATE POLICY members_admin_all ON tada_members
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
DROP POLICY IF EXISTS members_staff_read ON tada_members;
CREATE POLICY members_staff_read ON tada_members
  FOR SELECT TO authenticated USING (tada_is_staff());

-- 投票名冊：admin 全權；staff 可讀、可更新（報到、領取勾記）
DROP POLICY IF EXISTS v_members_admin_all ON tada_v_members;
CREATE POLICY v_members_admin_all ON tada_v_members
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
DROP POLICY IF EXISTS v_members_staff_read ON tada_v_members;
CREATE POLICY v_members_staff_read ON tada_v_members
  FOR SELECT TO authenticated USING (tada_is_staff());
DROP POLICY IF EXISTS v_members_staff_update ON tada_v_members;
CREATE POLICY v_members_staff_update ON tada_v_members
  FOR UPDATE TO authenticated USING (tada_is_staff()) WITH CHECK (tada_is_staff());

-- 入會申請、繳費回報：只有 admin
DROP POLICY IF EXISTS applications_admin_all ON tada_applications;
CREATE POLICY applications_admin_all ON tada_applications
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
DROP POLICY IF EXISTS payments_admin_all ON tada_payments;
CREATE POLICY payments_admin_all ON tada_payments
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());

NOTIFY pgrst, 'reload schema';

-- ── 名單：把下面換成實際的人再執行 ─────────────────────────────────────
-- Google 登入用的是 Gmail（或 Workspace 信箱）；現場共用帳號用 Email＋密碼，
-- 先到 Dashboard → Authentication → Users → Add user 建好，再把信箱加進來。
--
-- INSERT INTO tada_staff (email, role, name) VALUES
--   ('你的gmail@gmail.com',       'admin', '方乃正'),
--   ('秘書長的gmail@gmail.com',   'admin', '秘書長'),
--   ('staff@tada-ai.org.tw',      'staff', '現場共用帳號')
-- ON CONFLICT (email) DO UPDATE SET role = EXCLUDED.role, name = EXCLUDED.name, active = TRUE;
