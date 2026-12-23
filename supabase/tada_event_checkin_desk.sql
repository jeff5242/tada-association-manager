-- ============================================================================
-- 活動報到：iPad 報到台（工作人員點名字報到，寫進同一張 tada_event_checkins）
-- 前置：tada_event_checkin.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
--   - method：'line'＝本人掃 QR Code 用 LINE 報到；'desk'＝工作人員在報到台點名報到
--   - 報到台不受報到時段限制，只限後台人員（tada_is_staff）；工作人員當面認人，標「已驗證」
--   - 報到台的紀錄 responder_id＝'desk:'||md5(姓名)，不佔用任何人的 LINE 帳號
--   - 點錯：結果頁或報到台按「取消報到」（沿用 staff 刪除權限）
-- ============================================================================

ALTER TABLE tada_event_checkins
  ADD COLUMN IF NOT EXISTS method     TEXT NOT NULL DEFAULT 'line' CHECK (method IN ('line', 'desk')),
  ADD COLUMN IF NOT EXISTS checked_by TEXT CHECK (char_length(checked_by) <= 120);

CREATE OR REPLACE FUNCTION event_checkin_desk(p_code TEXT, p_name TEXT, p_guest BOOLEAN, p_org TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name  TEXT := btrim(coalesce(p_name, ''));
  v_org   TEXT := nullif(btrim(coalesce(p_org, '')), '');
  v_guest BOOLEAN := coalesce(p_guest, FALSE);
  v_row   tada_event_checkins;
BEGIN
  IF NOT tada_is_staff() THEN RAISE EXCEPTION '請先登入後台。'; END IF;
  IF NOT EXISTS (SELECT 1 FROM tada_event_checkin_keys WHERE event_code = p_code) THEN
    RAISE EXCEPTION '這場活動沒有開啟報到。';
  END IF;
  IF char_length(v_name) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION '請輸入姓名。'; END IF;
  IF char_length(coalesce(v_org, '')) > 60 THEN RAISE EXCEPTION '單位名稱太長了。'; END IF;
  IF v_guest THEN
    IF EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = p_code AND name = v_name) THEN
      RAISE EXCEPTION '%在名單上，請直接點名單上的名字。', v_name;
    END IF;
  ELSIF NOT EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = p_code AND name = v_name) THEN
    RAISE EXCEPTION '%不在名單上。', v_name;
  END IF;
  SELECT * INTO v_row FROM tada_event_checkins WHERE event_code = p_code AND name = v_name;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'already', TRUE, 'name', v_row.name, 'method', v_row.method,
                              'checked_in_at', v_row.checked_in_at);
  END IF;
  INSERT INTO tada_event_checkins (event_code, name, kind, org, verified, responder_id, method, checked_by)
  VALUES (p_code, v_name, CASE WHEN v_guest THEN 'guest' ELSE 'roster' END, CASE WHEN v_guest THEN v_org END,
          TRUE, 'desk:' || md5(v_name), 'desk', lower(coalesce(auth.jwt() ->> 'email', '')))
  RETURNING * INTO v_row;
  RETURN jsonb_build_object('ok', TRUE, 'already', FALSE, 'name', v_row.name, 'method', 'desk',
                            'checked_in_at', v_row.checked_in_at);
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION '%剛剛已經報到了，請重新整理。', v_name;
END $$;

REVOKE ALL ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT) TO authenticated;
