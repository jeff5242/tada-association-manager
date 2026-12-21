-- ============================================================================
-- 活動出席調查 v2：名單制（從名單選姓名＋手機後三碼驗證）＋記錄 LINE 暱稱
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
-- 依賴：tada_event_survey.sql
--
-- 某場活動在 tada_event_survey_roster 有名單時，頁面改成：
--   1. 填寫者從名單選自己是誰（或選「不在名單上」）
--   2. 名單上的人：輸入會員名冊登記手機的後三碼驗證，通過後手機由名冊帶入
--      名冊沒有手機的人：跳過驗證直接回報，手機選填，回覆標為「未驗證」
--   3. 出席人員姓名從名單選；非名單上的同行者可以自行輸入
-- 後三碼連續錯 5 次，該姓名鎖 15 分鐘（防止 1000 組亂試）。
-- 名單上的手機只在伺服器端比對，頁面只拿得到前 4 碼。
-- ============================================================================

-- ── 名單 ─────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS tada_event_survey_roster (
  event_code TEXT NOT NULL REFERENCES tada_event_surveys(code) ON UPDATE CASCADE ON DELETE CASCADE,
  name       TEXT NOT NULL CHECK (char_length(name) BETWEEN 1 AND 40),
  role       TEXT NOT NULL DEFAULT '' CHECK (char_length(role) <= 20),
  sort       INT NOT NULL DEFAULT 0,
  PRIMARY KEY (event_code, name)
);
ALTER TABLE tada_event_survey_roster ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS event_survey_roster_staff_read ON tada_event_survey_roster;
CREATE POLICY event_survey_roster_staff_read ON tada_event_survey_roster
  FOR SELECT TO authenticated USING (tada_is_staff());
DROP POLICY IF EXISTS event_survey_roster_admin_write ON tada_event_survey_roster;
CREATE POLICY event_survey_roster_admin_write ON tada_event_survey_roster
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
REVOKE ALL ON tada_event_survey_roster FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON tada_event_survey_roster TO authenticated;

-- ── 驗證失敗紀錄（只有 RPC 會讀寫）────────────────────────────────
CREATE TABLE IF NOT EXISTS tada_event_survey_fails (
  event_code TEXT NOT NULL,
  name       TEXT NOT NULL,
  at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tada_event_survey_fails_idx ON tada_event_survey_fails (event_code, name, at DESC);
ALTER TABLE tada_event_survey_fails ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON tada_event_survey_fails FROM anon, authenticated;

-- ── 回覆表加欄位 ─────────────────────────────────────────────────
ALTER TABLE tada_event_survey_responses
  ADD COLUMN IF NOT EXISTS roster_name       TEXT CHECK (char_length(roster_name) <= 40),
  ADD COLUMN IF NOT EXISTS verified          BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS line_display_name TEXT CHECK (char_length(line_display_name) <= 100);
-- 備註的常用選項（頁面上點一下就加進備註）；空陣列＝用頁面內建的預設選項
ALTER TABLE tada_event_surveys
  ADD COLUMN IF NOT EXISTS note_chips TEXT[] NOT NULL DEFAULT '{}';

-- 名冊沒有手機的理監事可以不填手機
ALTER TABLE tada_event_survey_responses ALTER COLUMN mobile DROP NOT NULL;

-- ── 會員名冊裡某個姓名的手機（本人＋團體會員代表），只回 09 開頭 10 碼 ──
CREATE OR REPLACE FUNCTION tada_member_mobiles(p_name TEXT)
RETURNS TEXT[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH p AS (
    SELECT regexp_replace(coalesce(m.mobile, ''), '[^0-9]', '', 'g') AS ph
      FROM tada_members m
     WHERE NOT coalesce(m.hidden, FALSE)
       AND replace(m.name, ' ', '') = replace(p_name, ' ', '')
    UNION
    SELECT regexp_replace(coalesce(r ->> 'tel', ''), '[^0-9]', '', 'g')
      FROM tada_members m,
           jsonb_array_elements(CASE WHEN jsonb_typeof(m.reps::jsonb) = 'array' THEN m.reps::jsonb ELSE '[]'::jsonb END) r
     WHERE NOT coalesce(m.hidden, FALSE)
       AND replace(r ->> 'name', ' ', '') = replace(p_name, ' ', '')
  )
  SELECT coalesce(array_agg(DISTINCT ph), '{}') FROM p WHERE ph ~ '^09[0-9]{8}$'
$$;
REVOKE ALL ON FUNCTION tada_member_mobiles(TEXT) FROM PUBLIC, anon, authenticated;

-- ── 活動資訊：多回 roster（姓名、職稱、手機前 4 碼）──────────────
CREATE OR REPLACE FUNCTION event_survey_info(p_code TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
           'code', s.code, 'title', s.title, 'date_text', s.date_text,
           'venue', s.venue, 'hsr_station', s.hsr_station, 'intro', s.intro,
           'max_headcount', s.max_headcount, 'deadline', s.deadline,
           'accepting', s.is_open AND (s.deadline IS NULL OR now() < s.deadline),
           'note_chips', to_jsonb(s.note_chips),
           'roster', coalesce((
             SELECT jsonb_agg(jsonb_build_object(
                      'name', r.name, 'role', r.role,
                      -- 名冊有多支手機時不給提示，只說「已登記」
                      'mobile_hint', CASE WHEN cardinality(mm.ph) = 1 THEN left(mm.ph[1], 4) END,
                      'has_mobile', cardinality(mm.ph) > 0)
                    ORDER BY r.sort, r.name)
               FROM tada_event_survey_roster r
               CROSS JOIN LATERAL (SELECT tada_member_mobiles(r.name) AS ph) mm
              WHERE r.event_code = s.code), '[]'::jsonb))
  FROM tada_event_surveys s
  WHERE CASE WHEN coalesce(btrim(p_code), '') = '' THEN s.is_open ELSE s.code = btrim(p_code) END
  ORDER BY s.created_at DESC
  LIMIT 1
$$;

-- 自己的回覆：多回 roster_name、verified、line_display_name
CREATE OR REPLACE FUNCTION event_survey_mine(p_code TEXT, p_responder TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
           'contact_name', r.contact_name, 'org', r.org,
           -- 驗證過的手機來自名冊，不回傳給頁面
           'mobile', CASE WHEN r.verified THEN NULL ELSE r.mobile END,
           'roster_name', r.roster_name, 'verified', r.verified,
           'attending', r.attending, 'headcount', r.headcount,
           'attendee_names', to_jsonb(r.attendee_names),
           'hsr_pickup', r.hsr_pickup, 'hsr_count', r.hsr_count,
           'hsr_arrival', r.hsr_arrival, 'note', r.note, 'updated_at', r.updated_at)
  FROM tada_event_survey_responses r
  WHERE r.event_code = p_code AND r.responder_id = p_responder
$$;

-- ── 送出：名單制的身分驗證在這裡做，其餘欄位檢查沿用原本的邏輯 ──────
-- 回傳 {ok:false, error} 而不是 RAISE 的情況：後三碼錯誤（要留下失敗紀錄，RAISE 會一起回滾）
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
  v_last3     TEXT := regexp_replace(coalesce(p ->> 'mobile_last3', ''), '[^0-9]', '', 'g');
  v_roster    TEXT := nullif(btrim(coalesce(p ->> 'roster_name', '')), '');
  v_line_nick TEXT := nullif(left(btrim(coalesce(p ->> 'line_display_name', '')), 100), '');
  v_attending BOOLEAN := coalesce((p ->> 'attending')::boolean, FALSE);
  v_has_roster BOOLEAN;
  v_verified  BOOLEAN := FALSE;
  v_mobiles   TEXT[];
  v_hit       TEXT;
  v_fails     INT;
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

  v_has_roster := EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = v_code);
  IF v_has_roster AND v_roster IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM tada_event_survey_roster WHERE event_code = v_code AND name = v_roster) THEN
      RAISE EXCEPTION '名單上沒有這個姓名，請重新選擇。';
    END IF;
    v_name := v_roster;
    v_mobiles := tada_member_mobiles(v_roster);
    -- 同一個填寫者先前已用同一個姓名驗證過 → 修改回覆時不必再輸入後三碼
    SELECT r.mobile INTO v_hit FROM tada_event_survey_responses r
     WHERE r.event_code = v_code AND r.responder_id = v_rid AND r.roster_name = v_roster AND r.verified;
    IF v_hit IS NOT NULL THEN
      v_mobile := v_hit;
      v_verified := TRUE;
    ELSIF cardinality(v_mobiles) > 0 THEN
      SELECT count(*) INTO v_fails FROM tada_event_survey_fails
       WHERE event_code = v_code AND name = v_roster AND at > now() - interval '15 minutes';
      IF v_fails >= 5 THEN
        RAISE EXCEPTION '手機後三碼錯誤太多次，請 15 分鐘後再試，或聯絡秘書處。';
      END IF;
      SELECT m INTO v_hit FROM unnest(v_mobiles) m WHERE right(m, 3) = v_last3 LIMIT 1;
      IF v_last3 !~ '^[0-9]{3}$' OR v_hit IS NULL THEN
        INSERT INTO tada_event_survey_fails (event_code, name) VALUES (v_code, v_roster);
        RETURN jsonb_build_object('ok', FALSE, 'error',
          format('手機後三碼和會員名冊登記的不符（剩 %s 次機會）。', greatest(0, 4 - v_fails)));
      END IF;
      v_mobile := v_hit;
      v_verified := TRUE;
    ELSE
      -- 名冊沒有手機：跳過驗證，手機選填（有填才檢查格式）
      v_mobile := nullif(v_mobile, '');
    END IF;
  ELSIF v_has_roster THEN
    v_roster := NULL;   -- 選「不在名單上」：照一般方式填姓名與手機，未驗證
  ELSE
    v_roster := NULL;
  END IF;

  IF char_length(v_name) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION '請填寫聯絡人姓名。'; END IF;
  IF (v_mobile IS NOT NULL OR v_roster IS NULL) AND coalesce(v_mobile, '') !~ '^09[0-9]{8}$' THEN
    RAISE EXCEPTION '手機號碼請填 09 開頭的 10 碼。';
  END IF;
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
    IF (SELECT count(DISTINCT n) FROM unnest(v_names) n) <> v_head THEN
      RAISE EXCEPTION '出席人員姓名重複了，請檢查。';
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
     attendee_names, hsr_pickup, hsr_count, hsr_arrival, note, roster_name, verified, line_display_name)
  VALUES
    (v_code, v_rid, v_rid ~ '^U[0-9a-f]{32}$', v_name, v_org, v_mobile, v_attending, v_head,
     v_names, v_pickup, v_hsr_count, v_arrival, v_note, v_roster, v_verified, v_line_nick)
  ON CONFLICT (event_code, responder_id) DO UPDATE SET
    contact_name = EXCLUDED.contact_name, org = EXCLUDED.org, mobile = EXCLUDED.mobile,
    attending = EXCLUDED.attending, headcount = EXCLUDED.headcount,
    attendee_names = EXCLUDED.attendee_names, hsr_pickup = EXCLUDED.hsr_pickup,
    hsr_count = EXCLUDED.hsr_count, hsr_arrival = EXCLUDED.hsr_arrival,
    note = EXCLUDED.note, roster_name = EXCLUDED.roster_name, verified = EXCLUDED.verified,
    line_display_name = coalesce(EXCLUDED.line_display_name, r.line_display_name),
    updated_at = now()
  RETURNING r.id INTO v_id;

  RETURN jsonb_build_object('ok', TRUE, 'id', v_id, 'headcount', v_head, 'hsr_count', v_hsr_count,
                            'verified', v_verified);
EXCEPTION
  WHEN invalid_text_representation THEN
    RAISE EXCEPTION '資料格式不正確，請重新整理頁面後再送出。';
END;
$$;

-- ── 群組回報用的統計：只有人數，沒有姓名與手機 ─────────────────────
CREATE OR REPLACE FUNCTION event_survey_stats(p_code TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
           'replies',        count(r.id),
           'attending',      count(r.id) FILTER (WHERE r.attending),
           'declined',       count(r.id) FILTER (WHERE NOT r.attending),
           'headcount',      coalesce(sum(r.headcount), 0),
           'hsr_count',      coalesce(sum(r.hsr_count), 0),
           'roster_total',   (SELECT count(*) FROM tada_event_survey_roster WHERE event_code = s.code),
           'roster_replied', count(DISTINCT r.roster_name))
  FROM tada_event_surveys s
  LEFT JOIN tada_event_survey_responses r ON r.event_code = s.code
  WHERE s.code = p_code
  GROUP BY s.code
$$;
REVOKE ALL ON FUNCTION event_survey_stats(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION event_survey_stats(TEXT) TO anon, authenticated;

REVOKE ALL ON FUNCTION event_survey_info(TEXT), event_survey_mine(TEXT, TEXT), event_survey_submit(JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION event_survey_info(TEXT), event_survey_mine(TEXT, TEXT), event_survey_submit(JSONB)
  TO anon, authenticated;
