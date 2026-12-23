-- ============================================================================
-- 活動報到管理（後台）：自己建立報到活動、調整報到時段、換新報到碼、看各場報到人數
-- 前置：tada_event_checkin.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
--   - event_checkin_create   管理者建立報到活動（新活動，或替現有的出席調查加上報到）
--   - event_checkin_set_key  管理者調整報到時段；可同時換新報到碼（QR Code 外流時用，舊碼立即失效）
--   - event_checkin_overview 後台人員看各場報到活動與人數
-- 報到活動沿用 tada_event_surveys 當活動主檔；新建的活動 is_open = FALSE，
-- 不會變成出席調查的預設活動（不帶 e 參數打開出席調查時，抓的是開放中的最新一場）。
-- ============================================================================

CREATE OR REPLACE FUNCTION tada_new_checkin_token()
RETURNS TEXT LANGUAGE sql VOLATILE AS $$ SELECT left(replace(gen_random_uuid()::text, '-', ''), 20) $$;
REVOKE ALL ON FUNCTION tada_new_checkin_token() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION event_checkin_create(p JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_existing TEXT := nullif(btrim(coalesce(p ->> 'existing_code', '')), '');
  v_title    TEXT := btrim(coalesce(p ->> 'title', ''));
  v_date     TEXT := btrim(coalesce(p ->> 'date_text', ''));
  v_venue    TEXT := btrim(coalesce(p ->> 'venue', ''));
  v_from     TIMESTAMPTZ;
  v_until    TIMESTAMPTZ;
  v_code     TEXT;
  v_item     JSONB;
  v_name     TEXT;
  v_role     TEXT;
  v_sort     INT := 0;
BEGIN
  IF NOT tada_is_admin() THEN RAISE EXCEPTION '只有管理者可以建立報到活動。'; END IF;
  BEGIN
    v_from := (p ->> 'valid_from')::timestamptz;
    v_until := (p ->> 'valid_until')::timestamptz;
  EXCEPTION WHEN others THEN RAISE EXCEPTION '報到開始、結束時間格式不正確。';
  END;
  IF v_from IS NULL OR v_until IS NULL THEN RAISE EXCEPTION '請填報到開始與結束時間。'; END IF;
  IF v_until <= v_from THEN RAISE EXCEPTION '報到結束時間必須晚於開始時間。'; END IF;
  IF v_until - v_from > interval '7 days' THEN RAISE EXCEPTION '報到時段最長 7 天。'; END IF;

  IF v_existing IS NOT NULL THEN
    -- 替現有的出席調查加上報到：沿用它的名單
    IF NOT EXISTS (SELECT 1 FROM tada_event_surveys WHERE code = v_existing) THEN
      RAISE EXCEPTION '找不到這場出席調查。';
    END IF;
    IF EXISTS (SELECT 1 FROM tada_event_checkin_keys WHERE event_code = v_existing) THEN
      RAISE EXCEPTION '這場活動已經有報到 QR Code 了。';
    END IF;
    v_code := v_existing;
  ELSE
    IF char_length(v_title) NOT BETWEEN 1 AND 80 THEN RAISE EXCEPTION '請填活動名稱（80 字以內）。'; END IF;
    IF char_length(v_date) > 60 THEN RAISE EXCEPTION '日期與時間太長了（60 字以內）。'; END IF;
    IF char_length(v_venue) > 120 THEN RAISE EXCEPTION '地點太長了（120 字以內）。'; END IF;
    IF jsonb_typeof(coalesce(p -> 'roster', '[]'::jsonb)) <> 'array' OR jsonb_array_length(coalesce(p -> 'roster', '[]'::jsonb)) > 300 THEN
      RAISE EXCEPTION '名單最多 300 位。';
    END IF;
    v_code := 'ck-' || to_char(now() AT TIME ZONE 'Asia/Taipei', 'YYMMDD') || '-' || left(md5(gen_random_uuid()::text), 4);
    INSERT INTO tada_event_surveys (code, title, date_text, venue, is_open)
    VALUES (v_code, v_title, v_date, v_venue, FALSE);
    FOR v_item IN SELECT * FROM jsonb_array_elements(coalesce(p -> 'roster', '[]'::jsonb)) LOOP
      v_name := btrim(coalesce(v_item ->> 'name', ''));
      v_role := btrim(coalesce(v_item ->> 'role', ''));
      IF char_length(v_name) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION '名單第 % 位的姓名不正確。', v_sort + 1; END IF;
      IF char_length(v_role) > 20 THEN RAISE EXCEPTION '%的職稱太長了（20 字以內）。', v_name; END IF;
      v_sort := v_sort + 1;
      INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES (v_code, v_name, v_role, v_sort)
      ON CONFLICT (event_code, name) DO NOTHING;
    END LOOP;
  END IF;

  INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until)
  VALUES (v_code, tada_new_checkin_token(), v_from, v_until);
  RETURN jsonb_build_object('ok', TRUE, 'code', v_code,
    'roster_count', (SELECT count(*) FROM tada_event_survey_roster WHERE event_code = v_code));
END $$;

CREATE OR REPLACE FUNCTION event_checkin_set_key(p_code TEXT, p_from TIMESTAMPTZ, p_until TIMESTAMPTZ, p_regenerate BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT tada_is_admin() THEN RAISE EXCEPTION '只有管理者可以修改報到設定。'; END IF;
  IF p_from IS NULL OR p_until IS NULL OR p_until <= p_from THEN RAISE EXCEPTION '報到結束時間必須晚於開始時間。'; END IF;
  IF p_until - p_from > interval '7 days' THEN RAISE EXCEPTION '報到時段最長 7 天。'; END IF;
  UPDATE tada_event_checkin_keys
     SET valid_from = p_from, valid_until = p_until,
         token = CASE WHEN coalesce(p_regenerate, FALSE) THEN tada_new_checkin_token() ELSE token END
   WHERE event_code = p_code;
  IF NOT FOUND THEN RAISE EXCEPTION '這場活動沒有報到 QR Code。'; END IF;
  RETURN jsonb_build_object('ok', TRUE, 'regenerated', coalesce(p_regenerate, FALSE));
END $$;

CREATE OR REPLACE FUNCTION event_checkin_overview()
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT tada_is_staff() THEN RAISE EXCEPTION '請先登入後台。'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(jsonb_build_object(
             'code', s.code, 'title', s.title, 'date_text', s.date_text, 'venue', s.venue,
             'valid_from', k.valid_from, 'valid_until', k.valid_until,
             'roster_total', (SELECT count(*) FROM tada_event_survey_roster r WHERE r.event_code = s.code),
             'roster_in', (SELECT count(*) FROM tada_event_checkins c WHERE c.event_code = s.code AND c.kind = 'roster'),
             'guests_in', (SELECT count(*) FROM tada_event_checkins c WHERE c.event_code = s.code AND c.kind = 'guest'))
           ORDER BY k.valid_from DESC)
      FROM tada_event_checkin_keys k JOIN tada_event_surveys s ON s.code = k.event_code), '[]'::jsonb);
END $$;

REVOKE ALL ON FUNCTION event_checkin_create(JSONB), event_checkin_set_key(TEXT, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN),
  event_checkin_overview() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION event_checkin_create(JSONB), event_checkin_set_key(TEXT, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN),
  event_checkin_overview() TO authenticated;

-- 後台頁讀活動名稱與名單（RLS 已限 staff；這裡補資料表權限，已有就不變）
GRANT SELECT ON tada_event_survey_roster TO authenticated;
