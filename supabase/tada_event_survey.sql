-- ============================================================================
-- 活動出席調查（LINE 發連結 → /survey/ 填寫：出席人數、出席人員姓名、高鐵站接送）
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
-- 依賴：tada_auth_roles.sql（tada_is_staff）
--
-- 權限總覽：
--   tada_event_surveys：staff 可讀；admin 可寫（新增／開關活動）
--   tada_event_survey_responses：staff 可讀；anon 讀寫皆不可（回覆含姓名與手機）
--   公開入口只有三支 SECURITY DEFINER RPC：
--     event_survey_info(code)          活動標題、日期、地點、高鐵站、是否開放
--     event_survey_mine(code, rid)     只回這個填寫者自己的那一筆（讓他改）
--     event_survey_submit(payload)     驗證後新增或更新自己的那一筆
--   填寫者識別（rid）：LINE 內開啟＝LINE userId；一般瀏覽器＝localStorage 的 web-UUID。
--   與 /rsvp/ 相同的信任等級：知道別人的 rid 才能改別人的回覆。
-- ============================================================================

-- ── 活動（一場活動一列；頁面用 ?e=<code> 指定，未指定時取最新一場開放中的）──
CREATE TABLE IF NOT EXISTS tada_event_surveys (
  code        TEXT PRIMARY KEY CHECK (code ~ '^[a-z0-9][a-z0-9-]{1,40}$'),
  title       TEXT NOT NULL CHECK (char_length(title) BETWEEN 1 AND 80),
  date_text   TEXT NOT NULL DEFAULT '' CHECK (char_length(date_text) <= 60),
  venue       TEXT NOT NULL DEFAULT '' CHECK (char_length(venue) <= 120),
  hsr_station TEXT CHECK (char_length(hsr_station) <= 20),   -- NULL＝這場不提供高鐵接送，頁面不顯示接送題
  intro       TEXT NOT NULL DEFAULT '' CHECK (char_length(intro) <= 500),
  max_headcount INT NOT NULL DEFAULT 10 CHECK (max_headcount BETWEEN 1 AND 30),
  deadline    TIMESTAMPTZ,                                     -- NULL＝不設截止時間
  is_open     BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ── 回覆（同一場活動、同一個填寫者只有一筆；再填一次＝更新）──────────
CREATE TABLE IF NOT EXISTS tada_event_survey_responses (
  id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_code     TEXT NOT NULL REFERENCES tada_event_surveys(code) ON UPDATE CASCADE,
  responder_id   TEXT NOT NULL CHECK (char_length(responder_id) BETWEEN 8 AND 80),
  via_line       BOOLEAN NOT NULL DEFAULT FALSE,
  contact_name   TEXT NOT NULL CHECK (char_length(contact_name) BETWEEN 1 AND 40),
  org            TEXT CHECK (char_length(org) <= 80),
  mobile         TEXT NOT NULL CHECK (mobile ~ '^09[0-9]{8}$'),
  attending      BOOLEAN NOT NULL,
  headcount      INT NOT NULL CHECK (headcount BETWEEN 0 AND 30),
  attendee_names TEXT[] NOT NULL DEFAULT '{}',
  hsr_pickup     BOOLEAN NOT NULL DEFAULT FALSE,
  hsr_count      INT NOT NULL DEFAULT 0 CHECK (hsr_count >= 0),
  hsr_arrival    TEXT CHECK (char_length(hsr_arrival) <= 60),
  note           TEXT CHECK (char_length(note) <= 300),
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (event_code, responder_id),
  CHECK (attending OR (headcount = 0 AND NOT hsr_pickup)),
  CHECK (NOT attending OR headcount >= 1),
  CHECK (cardinality(attendee_names) = headcount),
  CHECK (hsr_pickup = (hsr_count > 0)),
  CHECK (hsr_count <= headcount)
);
CREATE INDEX IF NOT EXISTS tada_event_survey_responses_event_idx
  ON tada_event_survey_responses (event_code, updated_at DESC);

ALTER TABLE tada_event_surveys ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_event_survey_responses ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS event_surveys_staff_read ON tada_event_surveys;
CREATE POLICY event_surveys_staff_read ON tada_event_surveys
  FOR SELECT TO authenticated USING (tada_is_staff());
DROP POLICY IF EXISTS event_surveys_admin_write ON tada_event_surveys;
CREATE POLICY event_surveys_admin_write ON tada_event_surveys
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
DROP POLICY IF EXISTS event_survey_responses_staff_read ON tada_event_survey_responses;
CREATE POLICY event_survey_responses_staff_read ON tada_event_survey_responses
  FOR SELECT TO authenticated USING (tada_is_staff());

REVOKE ALL ON tada_event_surveys, tada_event_survey_responses FROM anon;
GRANT SELECT, INSERT, UPDATE ON tada_event_surveys TO authenticated;
GRANT SELECT ON tada_event_survey_responses TO authenticated;

-- ── 公開 RPC ────────────────────────────────────────────────────────

-- 活動資訊。p_code 空白 → 最新一場開放中的活動。查無 → NULL。
CREATE OR REPLACE FUNCTION event_survey_info(p_code TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
           'code', s.code, 'title', s.title, 'date_text', s.date_text,
           'venue', s.venue, 'hsr_station', s.hsr_station, 'intro', s.intro,
           'max_headcount', s.max_headcount, 'deadline', s.deadline,
           'accepting', s.is_open AND (s.deadline IS NULL OR now() < s.deadline))
  FROM tada_event_surveys s
  WHERE CASE WHEN coalesce(btrim(p_code), '') = '' THEN s.is_open ELSE s.code = btrim(p_code) END
  ORDER BY s.created_at DESC
  LIMIT 1
$$;

-- 填寫者自己的那一筆（只回填表需要的欄位）
CREATE OR REPLACE FUNCTION event_survey_mine(p_code TEXT, p_responder TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
           'contact_name', r.contact_name, 'org', r.org, 'mobile', r.mobile,
           'attending', r.attending, 'headcount', r.headcount,
           'attendee_names', to_jsonb(r.attendee_names),
           'hsr_pickup', r.hsr_pickup, 'hsr_count', r.hsr_count,
           'hsr_arrival', r.hsr_arrival, 'note', r.note, 'updated_at', r.updated_at)
  FROM tada_event_survey_responses r
  WHERE r.event_code = p_code AND r.responder_id = p_responder
$$;

-- 送出／更新。錯誤用 RAISE，訊息直接給填寫者看，所以寫成中文。
CREATE OR REPLACE FUNCTION event_survey_submit(p JSONB)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_ev        tada_event_surveys;
  v_code      TEXT := btrim(coalesce(p ->> 'event_code', ''));
  v_rid       TEXT := btrim(coalesce(p ->> 'responder_id', ''));
  v_name      TEXT := btrim(coalesce(p ->> 'contact_name', ''));
  v_org       TEXT := nullif(btrim(coalesce(p ->> 'org', '')), '');
  v_mobile    TEXT := regexp_replace(coalesce(p ->> 'mobile', ''), '[^0-9]', '', 'g');
  v_attending BOOLEAN := coalesce((p ->> 'attending')::boolean, FALSE);
  v_head      INT := 0;
  v_names     TEXT[] := '{}';
  v_pickup    BOOLEAN := FALSE;
  v_hsr_count INT := 0;
  v_arrival   TEXT := NULL;
  v_note      TEXT := nullif(btrim(coalesce(p ->> 'note', '')), '');
  v_id        BIGINT;
BEGIN
  SELECT * INTO v_ev FROM tada_event_surveys WHERE code = v_code;
  IF NOT FOUND THEN RAISE EXCEPTION '找不到這場活動，請確認連結是否正確。'; END IF;
  IF NOT v_ev.is_open OR (v_ev.deadline IS NOT NULL AND now() >= v_ev.deadline) THEN
    RAISE EXCEPTION '這場活動的線上回覆已截止，如需變更請聯絡秘書處。';
  END IF;
  IF char_length(v_rid) NOT BETWEEN 8 AND 80 THEN RAISE EXCEPTION '頁面尚未載入完成，請重新開啟後再送出。'; END IF;
  IF char_length(v_name) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION '請填寫聯絡人姓名。'; END IF;
  IF v_mobile !~ '^09[0-9]{8}$' THEN RAISE EXCEPTION '手機號碼請填 09 開頭的 10 碼。'; END IF;
  IF char_length(coalesce(v_org, '')) > 80 THEN RAISE EXCEPTION '單位名稱太長（最多 80 字）。'; END IF;
  IF char_length(coalesce(v_note, '')) > 300 THEN RAISE EXCEPTION '備註太長（最多 300 字）。'; END IF;

  IF v_attending THEN
    v_head := coalesce((p ->> 'headcount')::int, 0);
    IF v_head NOT BETWEEN 1 AND v_ev.max_headcount THEN
      RAISE EXCEPTION '出席人數請填 1 到 % 位。', v_ev.max_headcount;
    END IF;
    SELECT coalesce(array_agg(btrim(x) ORDER BY ord), '{}') INTO v_names
      FROM jsonb_array_elements_text(coalesce(p -> 'attendee_names', '[]'::jsonb)) WITH ORDINALITY AS t(x, ord);
    IF cardinality(v_names) <> v_head THEN RAISE EXCEPTION '出席人員姓名的數量要和出席人數相同。'; END IF;
    IF EXISTS (SELECT 1 FROM unnest(v_names) n WHERE char_length(n) NOT BETWEEN 1 AND 40) THEN
      RAISE EXCEPTION '請填寫每一位出席人員的姓名。';
    END IF;

    IF v_ev.hsr_station IS NOT NULL THEN
      v_pickup := coalesce((p ->> 'hsr_pickup')::boolean, FALSE);
      IF v_pickup THEN
        v_hsr_count := coalesce((p ->> 'hsr_count')::int, 0);
        v_arrival := nullif(btrim(coalesce(p ->> 'hsr_arrival', '')), '');
        IF v_hsr_count NOT BETWEEN 1 AND v_head THEN
          RAISE EXCEPTION '接送人數請填 1 到 % 位（不能多於出席人數）。', v_head;
        END IF;
        IF v_arrival IS NULL THEN RAISE EXCEPTION '請填寫抵達%站的車次或時間。', v_ev.hsr_station; END IF;
        IF char_length(v_arrival) > 60 THEN RAISE EXCEPTION '車次或時間太長（最多 60 字）。'; END IF;
      END IF;
    END IF;
  END IF;

  INSERT INTO tada_event_survey_responses AS r
    (event_code, responder_id, via_line, contact_name, org, mobile, attending, headcount,
     attendee_names, hsr_pickup, hsr_count, hsr_arrival, note)
  VALUES
    (v_code, v_rid, v_rid ~ '^U[0-9a-f]{32}$', v_name, v_org, v_mobile, v_attending, v_head,
     v_names, v_pickup, v_hsr_count, v_arrival, v_note)
  ON CONFLICT (event_code, responder_id) DO UPDATE SET
    contact_name = EXCLUDED.contact_name, org = EXCLUDED.org, mobile = EXCLUDED.mobile,
    attending = EXCLUDED.attending, headcount = EXCLUDED.headcount,
    attendee_names = EXCLUDED.attendee_names, hsr_pickup = EXCLUDED.hsr_pickup,
    hsr_count = EXCLUDED.hsr_count, hsr_arrival = EXCLUDED.hsr_arrival,
    note = EXCLUDED.note, updated_at = now()
  RETURNING r.id INTO v_id;

  RETURN jsonb_build_object('ok', TRUE, 'id', v_id, 'headcount', v_head, 'hsr_count', v_hsr_count);
EXCEPTION
  WHEN invalid_text_representation THEN
    RAISE EXCEPTION '資料格式不正確，請重新整理頁面後再送出。';
END;
$$;

REVOKE ALL ON FUNCTION event_survey_info(TEXT), event_survey_mine(TEXT, TEXT), event_survey_submit(JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION event_survey_info(TEXT), event_survey_mine(TEXT, TEXT), event_survey_submit(JSONB)
  TO anon, authenticated;
