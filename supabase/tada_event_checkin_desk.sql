-- ============================================================================
-- 活動報到：iPad 報到台（工作人員點名字報到，寫進同一張 tada_event_checkins）
-- 前置：tada_event_checkin.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
--   - method：'line'＝本人掃 QR Code 用 LINE 報到；'desk'＝工作人員在報到台點名報到
--   - 報到台不受報到時段限制，只限後台人員（tada_is_staff）；工作人員當面認人，標「已驗證」
--   - 報到台的紀錄 responder_id＝'desk:'||md5(姓名)，不佔用任何人的 LINE 帳號
--   - 點錯：結果頁或報到台按「取消報到」（沿用 staff 刪除權限）
--   - 簽名（選填）：報到台跳出簽名框，簽了就存進 tada_event_checkin_signatures（透明底 PNG），
--     之後產生簽到文件時壓上去；取消報到時一併刪除
-- ============================================================================

ALTER TABLE tada_event_checkins
  ADD COLUMN IF NOT EXISTS method     TEXT NOT NULL DEFAULT 'line' CHECK (method IN ('line', 'desk')),
  ADD COLUMN IF NOT EXISTS checked_by TEXT CHECK (char_length(checked_by) <= 120);

CREATE TABLE IF NOT EXISTS tada_event_checkin_signatures (
  checkin_id BIGINT PRIMARY KEY REFERENCES tada_event_checkins(id) ON DELETE CASCADE,
  image      TEXT NOT NULL CHECK (image LIKE 'data:image/png;base64,%' AND char_length(image) <= 300000),
  signed_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE tada_event_checkin_signatures ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS event_checkin_signatures_staff_read ON tada_event_checkin_signatures;
CREATE POLICY event_checkin_signatures_staff_read ON tada_event_checkin_signatures
  FOR SELECT TO authenticated USING (tada_is_staff());
REVOKE ALL ON tada_event_checkin_signatures FROM anon;
GRANT SELECT ON tada_event_checkin_signatures TO authenticated;

-- 舊版沒有簽名參數；留著會和新版重載衝突（PostgREST 無法判斷該呼叫哪一個）
DROP FUNCTION IF EXISTS event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT);

CREATE OR REPLACE FUNCTION event_checkin_desk(p_code TEXT, p_name TEXT, p_guest BOOLEAN, p_org TEXT,
                                              p_signature TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name  TEXT := btrim(coalesce(p_name, ''));
  v_org   TEXT := nullif(btrim(coalesce(p_org, '')), '');
  v_guest BOOLEAN := coalesce(p_guest, FALSE);
  v_sig   TEXT := nullif(btrim(coalesce(p_signature, '')), '');
  v_row   tada_event_checkins;
BEGIN
  IF NOT tada_is_staff() THEN RAISE EXCEPTION '請先登入後台。'; END IF;
  IF NOT EXISTS (SELECT 1 FROM tada_event_checkin_keys WHERE event_code = p_code) THEN
    RAISE EXCEPTION '這場活動沒有開啟報到。';
  END IF;
  IF char_length(v_name) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION '請輸入姓名。'; END IF;
  IF char_length(coalesce(v_org, '')) > 60 THEN RAISE EXCEPTION '單位名稱太長了。'; END IF;
  IF v_sig IS NOT NULL AND (v_sig NOT LIKE 'data:image/png;base64,%' OR char_length(v_sig) > 300000) THEN
    RAISE EXCEPTION '簽名格式不正確，請清除後重簽。';
  END IF;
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
                              'checked_in_at', v_row.checked_in_at, 'signed', FALSE);
  END IF;
  INSERT INTO tada_event_checkins (event_code, name, kind, org, verified, responder_id, method, checked_by)
  VALUES (p_code, v_name, CASE WHEN v_guest THEN 'guest' ELSE 'roster' END, CASE WHEN v_guest THEN v_org END,
          TRUE, 'desk:' || md5(v_name), 'desk', lower(coalesce(auth.jwt() ->> 'email', '')))
  RETURNING * INTO v_row;
  IF v_sig IS NOT NULL THEN
    INSERT INTO tada_event_checkin_signatures (checkin_id, image) VALUES (v_row.id, v_sig);
  END IF;
  RETURN jsonb_build_object('ok', TRUE, 'already', FALSE, 'name', v_row.name, 'method', 'desk',
                            'checked_in_at', v_row.checked_in_at, 'signed', v_sig IS NOT NULL);
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION '%剛剛已經報到了，請重新整理。', v_name;
END $$;

REVOKE ALL ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT, TEXT) TO authenticated;
