-- ============================================================================
-- 活動現場報到：掃會場 QR Code → 用自己的 LINE 帳號報到
-- 前置：tada_event_survey.sql、tada_event_survey_roster.sql、tada_event_survey_proxy.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行；已產生的報到碼不會被換掉）
--
-- 規則：
--   - 會場 QR Code 帶一組「報到碼」（只印在現場，不放進 repo），只在報到時段內有效。
--     報到碼是固定的：拍下來轉傳給不在現場的人，在報到時段內仍可報到；
--     靠「一個 LINE 帳號只能報到一人」與後台名單人工核對來補足。
--   - 理監事：這個 LINE 帳號在出席調查驗證過本人 → 一鍵報到；
--     沒驗證過 → 選名字＋手機後三碼（錯 5 次鎖 15 分鐘，與出席調查共用計數）；
--     會員名冊沒有手機的人可直接報到，標「未驗證」。
--   - 來賓：輸入姓名與單位即可報到。
--   - 一個 LINE 帳號只能報到一人；同一個名字只能報到一次。
--   - 後台人員看得到報到名單，也可以取消報到（點錯、代人誤報時用）。
-- ============================================================================

-- 報到碼：每場一組，報到時段外無效
CREATE TABLE IF NOT EXISTS tada_event_checkin_keys (
  event_code  TEXT PRIMARY KEY REFERENCES tada_event_surveys(code) ON DELETE CASCADE,
  token       TEXT NOT NULL UNIQUE CHECK (char_length(token) >= 12),
  valid_from  TIMESTAMPTZ NOT NULL,
  valid_until TIMESTAMPTZ NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (valid_until > valid_from)
);
ALTER TABLE tada_event_checkin_keys ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS event_checkin_keys_staff_read ON tada_event_checkin_keys;
CREATE POLICY event_checkin_keys_staff_read ON tada_event_checkin_keys
  FOR SELECT TO authenticated USING (tada_is_staff());
DROP POLICY IF EXISTS event_checkin_keys_admin_write ON tada_event_checkin_keys;
CREATE POLICY event_checkin_keys_admin_write ON tada_event_checkin_keys
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());

-- 報到紀錄
CREATE TABLE IF NOT EXISTS tada_event_checkins (
  id                BIGSERIAL PRIMARY KEY,
  event_code        TEXT NOT NULL REFERENCES tada_event_surveys(code) ON DELETE CASCADE,
  name              TEXT NOT NULL CHECK (char_length(name) BETWEEN 1 AND 40),
  kind              TEXT NOT NULL CHECK (kind IN ('roster', 'guest')),
  org               TEXT CHECK (char_length(org) <= 60),
  verified          BOOLEAN NOT NULL DEFAULT FALSE,
  responder_id      TEXT NOT NULL CHECK (char_length(responder_id) BETWEEN 8 AND 80),
  line_display_name TEXT CHECK (char_length(line_display_name) <= 80),
  checked_in_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (event_code, name),
  UNIQUE (event_code, responder_id)
);
-- 合作意向（選填）：勾選時記錄條款版本與時間；不勾為 NULL。取消報到時一併消失
ALTER TABLE tada_event_checkins
  ADD COLUMN IF NOT EXISTS partner_intent_version TEXT CHECK (char_length(partner_intent_version) <= 40),
  ADD COLUMN IF NOT EXISTS partner_intent_at      TIMESTAMPTZ;
ALTER TABLE tada_event_checkins ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS event_checkins_staff_read ON tada_event_checkins;
CREATE POLICY event_checkins_staff_read ON tada_event_checkins
  FOR SELECT TO authenticated USING (tada_is_staff());
DROP POLICY IF EXISTS event_checkins_staff_delete ON tada_event_checkins;
CREATE POLICY event_checkins_staff_delete ON tada_event_checkins
  FOR DELETE TO authenticated USING (tada_is_staff());

-- 後台頁直接用 REST 讀（帶登入者權杖），由上面的 RLS 依角色放行；anon 不給任何資料表權限
GRANT SELECT, INSERT, UPDATE, DELETE ON tada_event_checkin_keys TO authenticated;
GRANT SELECT, DELETE ON tada_event_checkins TO authenticated;

-- 報到碼是否正確且在報到時段內：'ok' | 'bad_key' | 'not_yet' | 'closed'
CREATE OR REPLACE FUNCTION tada_checkin_key_state(p_code TEXT, p_key TEXT)
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT coalesce((
    SELECT CASE WHEN now() < k.valid_from THEN 'not_yet'
                WHEN now() > k.valid_until THEN 'closed'
                ELSE 'ok' END
      FROM tada_event_checkin_keys k
     WHERE k.event_code = p_code AND k.token = coalesce(p_key, '')), 'bad_key')
$$;
REVOKE ALL ON FUNCTION tada_checkin_key_state(TEXT, TEXT) FROM PUBLIC, anon, authenticated;

-- 這個 LINE 帳號在出席調查驗證過的名單姓名（沒有＝NULL）
CREATE OR REPLACE FUNCTION tada_checkin_known_name(p_code TEXT, p_responder TEXT)
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT r.roster_name FROM tada_event_survey_responses r
   WHERE r.event_code = p_code AND r.responder_id = p_responder
     AND r.verified AND r.proxy_by IS NULL
     AND EXISTS (SELECT 1 FROM tada_event_survey_roster ro
                  WHERE ro.event_code = p_code AND ro.name = r.roster_name)
   ORDER BY r.updated_at DESC LIMIT 1
$$;
REVOKE ALL ON FUNCTION tada_checkin_known_name(TEXT, TEXT) FROM PUBLIC, anon, authenticated;

-- 報到頁開啟時：報到碼不對或不在時段內只回原因，不給名單
CREATE OR REPLACE FUNCTION event_checkin_info(p_code TEXT, p_key TEXT, p_responder TEXT)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_state TEXT := tada_checkin_key_state(p_code, p_key);
  v_key   tada_event_checkin_keys;
  v_ev    JSONB;
  v_done  tada_event_checkins;
BEGIN
  IF v_state <> 'ok' THEN
    SELECT * INTO v_key FROM tada_event_checkin_keys WHERE event_code = p_code AND token = coalesce(p_key, '');
    RETURN jsonb_build_object('ok', FALSE, 'reason', v_state,
      'valid_from', CASE WHEN v_state = 'not_yet' THEN v_key.valid_from END);
  END IF;
  v_ev := event_survey_info(p_code);
  SELECT * INTO v_done FROM tada_event_checkins
   WHERE event_code = p_code AND responder_id = coalesce(p_responder, '');
  RETURN jsonb_build_object(
    'ok', TRUE,
    'code', p_code, 'title', v_ev ->> 'title', 'date_text', v_ev ->> 'date_text', 'venue', v_ev ->> 'venue',
    'roster', coalesce(v_ev -> 'roster', '[]'::jsonb),
    'checked_in_names', coalesce((SELECT jsonb_agg(c.name) FROM tada_event_checkins c
                                   WHERE c.event_code = p_code AND c.kind = 'roster'), '[]'::jsonb),
    'me', tada_checkin_known_name(p_code, coalesce(p_responder, '')),
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE jsonb_build_object(
              'name', v_done.name, 'kind', v_done.kind, 'checked_in_at', v_done.checked_in_at) END);
END $$;

-- 報到
-- 合作意向條款的現行版本；改條款文字（survey/checkin-notices.js）時要一起改這裡
CREATE OR REPLACE FUNCTION tada_partner_intent_version(p_agree TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN lower(coalesce(p_agree, '')) IN ('true', 't', '1') THEN 'milk-intent-v1' END
$$;
REVOKE ALL ON FUNCTION tada_partner_intent_version(TEXT) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION event_checkin(p JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_code     TEXT := btrim(coalesce(p ->> 'event_code', ''));
  v_rid      TEXT := btrim(coalesce(p ->> 'responder_id', ''));
  v_nick     TEXT := left(nullif(btrim(coalesce(p ->> 'line_display_name', '')), ''), 80);
  v_guest    BOOLEAN := coalesce((p ->> 'guest')::boolean, FALSE);
  v_name     TEXT := btrim(coalesce(p ->> 'name', ''));
  v_org      TEXT := nullif(btrim(coalesce(p ->> 'org', '')), '');
  v_last3    TEXT := coalesce(p ->> 'mobile_last3', '');
  v_intent   TEXT := tada_partner_intent_version(p ->> 'partner_intent');
  v_state    TEXT;
  v_mobiles  TEXT[];
  v_hit      TEXT;
  v_fails    INT;
  v_verified BOOLEAN := FALSE;
  v_row      tada_event_checkins;
BEGIN
  v_state := tada_checkin_key_state(v_code, p ->> 'key');
  IF v_state <> 'ok' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', v_state, 'error',
      CASE v_state WHEN 'not_yet' THEN '還沒到報到時間，請稍後再掃一次。'
                   WHEN 'closed'  THEN '報到時間已經結束，請找現場工作人員。'
                   ELSE '這個報到 QR Code 無效，請掃描會場張貼的 QR Code。' END);
  END IF;
  IF char_length(v_rid) NOT BETWEEN 8 AND 80 THEN
    RAISE EXCEPTION '請從 LINE 開啟報到頁。';
  END IF;

  -- 這個 LINE 帳號已經報到過 → 直接回報到結果
  SELECT * INTO v_row FROM tada_event_checkins WHERE event_code = v_code AND responder_id = v_rid;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'already', TRUE, 'name', v_row.name, 'kind', v_row.kind,
                              'verified', v_row.verified, 'checked_in_at', v_row.checked_in_at);
  END IF;

  IF v_name = '' OR char_length(v_name) > 40 THEN
    RAISE EXCEPTION '請選擇或輸入您的姓名。';
  END IF;

  IF v_guest THEN
    IF char_length(coalesce(v_org, '')) > 60 THEN RAISE EXCEPTION '單位名稱太長了。'; END IF;
    IF EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = v_code AND name = v_name) THEN
      RAISE EXCEPTION '%在理監事名單上，請改選「我是理監事」再從名單選擇。', v_name;
    END IF;
    IF EXISTS (SELECT 1 FROM tada_event_checkins WHERE event_code = v_code AND name = v_name) THEN
      RAISE EXCEPTION '「%」已經報到過了。同名的來賓，請在姓名後面加上單位。', v_name;
    END IF;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = v_code AND name = v_name) THEN
      RAISE EXCEPTION '請從名單選擇您的姓名。';
    END IF;
    SELECT * INTO v_row FROM tada_event_checkins WHERE event_code = v_code AND name = v_name;
    IF FOUND THEN
      RAISE EXCEPTION '%已經在 % 報到了。如果不是您本人報到的，請找現場工作人員。',
        v_name, to_char(v_row.checked_in_at AT TIME ZONE 'Asia/Taipei', 'HH24:MI');
    END IF;
    IF tada_checkin_known_name(v_code, v_rid) = v_name THEN
      v_verified := TRUE;
    ELSE
      v_mobiles := tada_member_mobiles(v_name);
      IF cardinality(v_mobiles) > 0 THEN
        SELECT count(*) INTO v_fails FROM tada_event_survey_fails
         WHERE event_code = v_code AND name = v_name AND at > now() - interval '15 minutes';
        IF v_fails >= 5 THEN
          RAISE EXCEPTION '手機後三碼錯誤太多次，請 15 分鐘後再試，或找現場工作人員。';
        END IF;
        SELECT m INTO v_hit FROM unnest(v_mobiles) m WHERE right(m, 3) = v_last3 LIMIT 1;
        IF v_last3 !~ '^[0-9]{3}$' OR v_hit IS NULL THEN
          INSERT INTO tada_event_survey_fails (event_code, name) VALUES (v_code, v_name);
          RETURN jsonb_build_object('ok', FALSE, 'error',
            format('手機後三碼和會員名冊登記的不符（剩 %s 次機會）。', greatest(0, 4 - v_fails)));
        END IF;
        v_verified := TRUE;
      END IF;
      -- 名冊沒有手機：可以報到，標未驗證，由工作人員核對
    END IF;
  END IF;

  INSERT INTO tada_event_checkins (event_code, name, kind, org, verified, responder_id, line_display_name,
                                   partner_intent_version, partner_intent_at)
  VALUES (v_code, v_name, CASE WHEN v_guest THEN 'guest' ELSE 'roster' END,
          CASE WHEN v_guest THEN v_org END, v_verified, v_rid, v_nick,
          v_intent, CASE WHEN v_intent IS NOT NULL THEN now() END)
  RETURNING * INTO v_row;
  RETURN jsonb_build_object('ok', TRUE, 'already', FALSE, 'name', v_row.name, 'kind', v_row.kind,
                            'verified', v_row.verified, 'checked_in_at', v_row.checked_in_at);
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION '這個名字或這個 LINE 帳號剛剛已經報到了，請重新開一次報到頁確認。';
END $$;

REVOKE ALL ON FUNCTION event_checkin_info(TEXT, TEXT, TEXT), event_checkin(JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION event_checkin_info(TEXT, TEXT, TEXT), event_checkin(JSONB) TO anon, authenticated;

-- ── 本次場次：第六屆第二次理監事聯席會議（2026-12-24 15:30） ───────────────
-- 報到碼在這裡隨機產生，只存在資料庫；已經有了就不換（印好的 QR Code 繼續有效）。
-- 報到時段從套用當下開始（前一晚可先用手機實測，測完在結果頁按「取消報到」），到會後 19:00。
INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until)
SELECT 'board-6-2', left(replace(gen_random_uuid()::text, '-', ''), 20),
       least(now(), '2026-12-24 14:00+08'::timestamptz), '2026-12-24 19:00+08'
 WHERE EXISTS (SELECT 1 FROM tada_event_surveys WHERE code = 'board-6-2')
ON CONFLICT (event_code) DO NOTHING;
