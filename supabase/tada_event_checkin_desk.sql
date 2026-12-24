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
--   - 補簽名：已報到（含 LINE 報到）的人可到報到台補簽，event_checkin_sign
--   - 報到拍照：報到台確認報到時拍一張，存 tada_event_checkin_photos；本人拒絕時記 photo_declined。
--     報到時段結束滿 30 天由 pg_cron 每天 03:00 刪除（tada_checkin_purge_photos）
--   - 合作意向（選填）：本人在報到台勾選才記錄，見 tada_event_checkin.sql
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

ALTER TABLE tada_event_checkins ADD COLUMN IF NOT EXISTS photo_declined BOOLEAN NOT NULL DEFAULT FALSE;

CREATE TABLE IF NOT EXISTS tada_event_checkin_photos (
  checkin_id BIGINT PRIMARY KEY REFERENCES tada_event_checkins(id) ON DELETE CASCADE,
  image      TEXT NOT NULL CHECK (image LIKE 'data:image/jpeg;base64,%' AND char_length(image) <= 400000),
  taken_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE tada_event_checkin_photos ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS event_checkin_photos_staff_read ON tada_event_checkin_photos;
CREATE POLICY event_checkin_photos_staff_read ON tada_event_checkin_photos
  FOR SELECT TO authenticated USING (tada_is_staff());
REVOKE ALL ON tada_event_checkin_photos FROM anon;
GRANT SELECT ON tada_event_checkin_photos TO authenticated;

-- 舊版參數較少；留著會和新版重載衝突（PostgREST 無法判斷該呼叫哪一個）
DROP FUNCTION IF EXISTS event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT);
DROP FUNCTION IF EXISTS event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT, TEXT);

CREATE OR REPLACE FUNCTION event_checkin_desk(p_code TEXT, p_name TEXT, p_guest BOOLEAN, p_org TEXT,
                                              p_signature TEXT DEFAULT NULL, p_photo TEXT DEFAULT NULL,
                                              p_photo_declined BOOLEAN DEFAULT FALSE,
                                              p_partner_intent BOOLEAN DEFAULT FALSE)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name  TEXT := btrim(coalesce(p_name, ''));
  v_org   TEXT := nullif(btrim(coalesce(p_org, '')), '');
  v_guest BOOLEAN := coalesce(p_guest, FALSE);
  v_sig   TEXT := nullif(btrim(coalesce(p_signature, '')), '');
  v_photo TEXT := nullif(btrim(coalesce(p_photo, '')), '');
  v_intent TEXT := tada_partner_intent_version(coalesce(p_partner_intent, FALSE)::text);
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
  IF v_photo IS NOT NULL AND (v_photo NOT LIKE 'data:image/jpeg;base64,%' OR char_length(v_photo) > 400000) THEN
    RAISE EXCEPTION '照片格式不正確，請重新報到。';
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
  INSERT INTO tada_event_checkins (event_code, name, kind, org, verified, responder_id, method, checked_by,
                                   photo_declined, partner_intent_version, partner_intent_at)
  VALUES (p_code, v_name, CASE WHEN v_guest THEN 'guest' ELSE 'roster' END, CASE WHEN v_guest THEN v_org END,
          TRUE, 'desk:' || md5(v_name), 'desk', lower(coalesce(auth.jwt() ->> 'email', '')),
          coalesce(p_photo_declined, FALSE) AND v_photo IS NULL, v_intent, CASE WHEN v_intent IS NOT NULL THEN now() END)
  RETURNING * INTO v_row;
  IF v_photo IS NOT NULL THEN
    INSERT INTO tada_event_checkin_photos (checkin_id, image) VALUES (v_row.id, v_photo);
  END IF;
  IF v_sig IS NOT NULL THEN
    INSERT INTO tada_event_checkin_signatures (checkin_id, image) VALUES (v_row.id, v_sig);
  END IF;
  RETURN jsonb_build_object('ok', TRUE, 'already', FALSE, 'name', v_row.name, 'method', 'desk',
                            'checked_in_at', v_row.checked_in_at, 'signed', v_sig IS NOT NULL,
                            'photo', v_photo IS NOT NULL, 'partner_intent', v_intent IS NOT NULL);
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION '%剛剛已經報到了，請重新整理。', v_name;
END $$;

REVOKE ALL ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_desk(TEXT, TEXT, BOOLEAN, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN) TO authenticated;

-- 補簽名：已報到的人（含用 LINE 報到）到報到台補簽；已有簽名時覆蓋為新簽名
CREATE OR REPLACE FUNCTION event_checkin_sign(p_code TEXT, p_name TEXT, p_signature TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_sig TEXT := nullif(btrim(coalesce(p_signature, '')), '');
  v_id  BIGINT;
BEGIN
  IF NOT tada_is_staff() THEN RAISE EXCEPTION '請先登入後台。'; END IF;
  IF v_sig IS NULL THEN RAISE EXCEPTION '請先簽名。'; END IF;
  IF v_sig NOT LIKE 'data:image/png;base64,%' OR char_length(v_sig) > 300000 THEN
    RAISE EXCEPTION '簽名格式不正確，請清除後重簽。';
  END IF;
  SELECT id INTO v_id FROM tada_event_checkins WHERE event_code = p_code AND name = btrim(coalesce(p_name, ''));
  IF v_id IS NULL THEN RAISE EXCEPTION '%還沒有報到，請先報到。', p_name; END IF;
  INSERT INTO tada_event_checkin_signatures (checkin_id, image) VALUES (v_id, v_sig)
  ON CONFLICT (checkin_id) DO UPDATE SET image = EXCLUDED.image, signed_at = now();
  RETURN jsonb_build_object('ok', TRUE, 'name', p_name);
END $$;
REVOKE ALL ON FUNCTION event_checkin_sign(TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_sign(TEXT, TEXT, TEXT) TO authenticated;

-- 照片保存期限：報到時段結束滿 30 天就刪除
CREATE OR REPLACE FUNCTION tada_checkin_purge_photos()
RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_n INT;
BEGIN
  DELETE FROM tada_event_checkin_photos p
   USING tada_event_checkins c, tada_event_checkin_keys k
   WHERE c.id = p.checkin_id AND k.event_code = c.event_code
     AND k.valid_until < now() - interval '30 days';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;
REVOKE ALL ON FUNCTION tada_checkin_purge_photos() FROM PUBLIC, anon, authenticated;

-- 每天台灣時間 03:00（UTC 19:00）執行；沒有 pg_cron 的環境（本機測試）略過
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('tada-checkin-photo-purge', '0 19 * * *', 'SELECT public.tada_checkin_purge_photos()');
  END IF;
END $$;
