-- ============================================================================
-- 公開頁面改走的窄 RPC（SEC-01 第二階段：收權限前，先把公開頁面的直接查表換掉）
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
-- 名冊收權限後，公開頁面（LINE 內的會員證、開票直播）不能再直接讀 tada_v_members。
-- 這兩支只回「頁面真正需要的那一點點」：
--   roster_name_by_no  ← card：掃受託人會員證後帶出姓名（必須知道確切編號才查得到）
--   election_turnout   ← election-live：只回統計數字，不回任何名單
-- ============================================================================

CREATE OR REPLACE FUNCTION roster_name_by_no(p_election UUID, p_no TEXT)
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT name FROM tada_v_members
  WHERE election_id = p_election AND member_no = p_no
  LIMIT 1
$$;

-- voters：可投票人數（團體每位代表一票）
-- checked：具投票權且已報到者
-- members：會員數（團體一家算一位；代表列的編號為「母號-N」）
CREATE OR REPLACE FUNCTION election_turnout(p_election UUID)
RETURNS JSON
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT json_build_object(
    'voters',  count(*),
    'checked', count(*) FILTER (WHERE is_checked_in),
    'members', count(DISTINCT CASE
                 WHEN member_type = 'group' OR member_no LIKE '%-%'
                 THEN 'g:' || split_part(member_no, '-', 1)
                 ELSE 'p:' || member_no
               END)
  )
  FROM tada_v_members
  WHERE election_id = p_election AND can_vote
$$;

REVOKE ALL ON FUNCTION roster_name_by_no(UUID, TEXT), election_turnout(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION roster_name_by_no(UUID, TEXT), election_turnout(UUID) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
