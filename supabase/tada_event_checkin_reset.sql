-- ============================================================================
-- 活動報到：一鍵清除某場活動的全部報到紀錄（測試後重置用）
-- 前置：tada_event_checkin.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
--   - 只限管理者（tada_is_admin）；LINE 報到與報到台的紀錄一起清除
--   - 只刪 tada_event_checkins，不動報到 QR Code、名單與出席調查回覆
--   - 回傳刪除筆數；前端要求輸入「清除」才呼叫
-- ============================================================================

CREATE OR REPLACE FUNCTION event_checkin_reset(p_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_n INT;
BEGIN
  IF NOT tada_is_admin() THEN RAISE EXCEPTION '只有管理者可以清除報到紀錄。'; END IF;
  IF NOT EXISTS (SELECT 1 FROM tada_event_checkin_keys WHERE event_code = p_code) THEN
    RAISE EXCEPTION '這場活動沒有開啟報到。';
  END IF;
  DELETE FROM tada_event_checkins WHERE event_code = p_code;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN jsonb_build_object('ok', TRUE, 'deleted', v_n);
END $$;

REVOKE ALL ON FUNCTION event_checkin_reset(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_reset(TEXT) TO authenticated;
