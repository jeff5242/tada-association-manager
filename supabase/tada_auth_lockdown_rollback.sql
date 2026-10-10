-- ============================================================================
-- 緊急還原：恢復四張會員表的匿名讀寫（撤銷 tada_auth_lockdown.sql 的效果）
-- 執行位置：Supabase SQL Editor → RUN
--
-- 只在收權限後出現「某個頁面讀不到資料、現場要先恢復運作」時使用；
-- 恢復後個資又會對公開金鑰開放，問題排除後請再跑一次 tada_auth_lockdown.sql。
-- 登入者的 policy（*_admin_all 等）保留不動。
-- ============================================================================

DROP POLICY IF EXISTS rollback_open_members ON tada_members;
CREATE POLICY rollback_open_members ON tada_members FOR ALL USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS rollback_open_v_members ON tada_v_members;
CREATE POLICY rollback_open_v_members ON tada_v_members FOR ALL USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS rollback_open_applications ON tada_applications;
CREATE POLICY rollback_open_applications ON tada_applications FOR ALL USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS rollback_open_payments ON tada_payments;
CREATE POLICY rollback_open_payments ON tada_payments FOR ALL USING (true) WITH CHECK (true);

NOTIFY pgrst, 'reload schema';
