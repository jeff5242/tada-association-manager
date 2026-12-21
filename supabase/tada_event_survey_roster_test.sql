-- ============================================================================
-- tada_event_survey_roster.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 本機：先套 tada_auth_roles.sql、tada_event_survey.sql、tada_event_survey_roster.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_event_surveys (code, title, hsr_station, is_open, max_headcount)
VALUES ('t-roster', '名單制測試', '台中', TRUE, 5),
       ('t-free', '無名單測試', NULL, TRUE, 5);
UPDATE tada_event_surveys SET note_chips = '{只參加會議,素食}' WHERE code = 't-roster';
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES
  ('t-roster', '測甲甲', '理事長', 1),
  ('t-roster', '測乙乙', '理事', 2),
  ('t-roster', '測丙丙', '監事', 3);
-- 測甲甲：個人會員手機；測乙乙：團體會員代表；測丙丙：名冊沒有手機
INSERT INTO tada_members (name, mobile) VALUES ('測甲甲', '0912-345-678');
INSERT INTO tada_members (name, reps) VALUES ('測試公司', '[{"name":"測乙乙","tel":"0987 654 321"}]');
INSERT INTO tada_members (name, mobile) VALUES ('測丙丙', NULL);

SET LOCAL ROLE anon;

DO $$ BEGIN
  PERFORM 1 FROM tada_event_survey_roster;
  RAISE EXCEPTION 'FAIL: anon 不應能讀 roster';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
DO $$ BEGIN
  PERFORM tada_member_mobiles('測甲甲');
  RAISE EXCEPTION 'FAIL: anon 不應能呼叫 tada_member_mobiles';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;

DO $$
DECLARE
  j JSONB;
  r JSONB;
  base JSONB := '{"event_code":"t-roster","responder_id":"U0123456789abcdef0123456789abcdef",
                  "line_display_name":"阿甲🌾","attending":true,"headcount":2,
                  "attendee_names":["測甲甲","同行者"],"hsr_pickup":false}';
BEGIN
  -- info：名單照 sort 排序，只給前 4 碼，不給完整手機
  j := event_survey_info('t-roster');
  IF jsonb_array_length(j -> 'roster') <> 3 THEN RAISE EXCEPTION 'FAIL roster size: %', j; END IF;
  r := j -> 'roster' -> 0;
  IF r ->> 'name' <> '測甲甲' OR r ->> 'mobile_hint' <> '0912' OR NOT (r ->> 'has_mobile')::boolean THEN
    RAISE EXCEPTION 'FAIL roster[0]: %', r;
  END IF;
  IF (j -> 'roster' -> 1) ->> 'mobile_hint' <> '0987' THEN RAISE EXCEPTION 'FAIL reps mobile hint: %', j; END IF;
  IF ((j -> 'roster' -> 2) ->> 'has_mobile')::boolean OR (j -> 'roster' -> 2) ->> 'mobile_hint' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL no-mobile member: %', j;
  END IF;
  IF j::text LIKE '%345678%' OR j::text LIKE '%654321%' THEN RAISE EXCEPTION 'FAIL info leaks full mobile'; END IF;
  IF jsonb_array_length(event_survey_info('t-free') -> 'roster') <> 0 THEN RAISE EXCEPTION 'FAIL free roster'; END IF;
  IF j -> 'note_chips' <> '["只參加會議","素食"]'::jsonb THEN RAISE EXCEPTION 'FAIL note_chips: %', j -> 'note_chips'; END IF;
  IF event_survey_info('t-free') -> 'note_chips' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL default note_chips'; END IF;

  -- 後三碼錯 → ok:false，留下失敗紀錄
  j := event_survey_submit(base || '{"roster_name":"測甲甲","mobile_last3":"000"}');
  IF (j ->> 'ok')::boolean OR position('剩 4 次' IN j ->> 'error') = 0 THEN RAISE EXCEPTION 'FAIL wrong last3: %', j; END IF;
  IF event_survey_mine('t-roster', 'U0123456789abcdef0123456789abcdef') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL wrong last3 still saved';
  END IF;

  -- 後三碼對 → 驗證通過，姓名與手機以名冊為準（頁面送來的姓名、手機都不算）
  j := event_survey_submit(base || '{"roster_name":"測甲甲","mobile_last3":"678","contact_name":"冒名","mobile":"0900000000"}');
  IF NOT (j ->> 'ok')::boolean OR NOT (j ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL right last3: %', j; END IF;
  j := event_survey_mine('t-roster', 'U0123456789abcdef0123456789abcdef');
  IF j ->> 'contact_name' <> '測甲甲' OR j ->> 'roster_name' <> '測甲甲' OR NOT (j ->> 'verified')::boolean
     OR j ->> 'mobile' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL verified mine: %', j;
  END IF;

  -- 團體會員代表的手機也能驗證
  j := event_survey_submit(base || '{"responder_id":"web-aaaaaaaa-1111","roster_name":"測乙乙","mobile_last3":"321","attendee_names":["測乙乙","同行者"]}');
  IF NOT (j ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL reps verify: %', j; END IF;

  -- 名冊沒有手機 → 跳過驗證，不填手機也能送出，標為未驗證
  j := event_survey_submit(base || '{"responder_id":"web-bbbbbbbb-2222","roster_name":"測丙丙","attendee_names":["測丙丙","同行者"]}');
  IF NOT (j ->> 'ok')::boolean OR (j ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL no-mobile skip: %', j; END IF;

  -- 不在名單上 → 自填姓名與完整手機，未驗證
  j := event_survey_submit(base || '{"responder_id":"web-cccccccc-3333","contact_name":"列席貴賓","mobile":"0911222333","attendee_names":["列席貴賓","同行者"]}');
  IF NOT (j ->> 'ok')::boolean OR (j ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL off-roster: %', j; END IF;

  -- 再送一次：沒帶後三碼（已驗證過）、也沒帶 LINE 暱稱 → 仍是已驗證，暱稱保留原本的
  j := event_survey_submit(base || '{"roster_name":"測甲甲","line_display_name":null}');
  IF NOT (j ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL re-submit keeps verified: %', j; END IF;
  -- 換一個填寫者（不同 LINE 帳號）選同一個姓名 → 還是要驗證
  j := event_survey_submit(base || '{"responder_id":"web-gggggggg-7777","roster_name":"測甲甲"}');
  IF (j ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL other responder skipped verify: %', j; END IF;
END $$;

-- 應被拒絕的輸入
DO $$
DECLARE
  c RECORD;
  base JSONB := '{"event_code":"t-roster","responder_id":"web-dddddddd-4444","attending":true,"headcount":1,
                  "attendee_names":["測丙丙"]}';
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('{"roster_name":"查無此人"}'::jsonb, '名單上沒有'),
    ('{"contact_name":"列席貴賓"}', '手機號碼'),                    -- 不在名單上卻沒填手機
    ('{"roster_name":"測丙丙","mobile":"123"}', '手機號碼'),        -- 沒手機的人選填，但填了就要格式正確
    ('{"roster_name":"測丙丙","headcount":2,"attendee_names":["測丙丙","測丙丙"]}', '重複')
  ) AS v(patch, needle) LOOP
    BEGIN
      PERFORM event_survey_submit(base || c.patch);
      RAISE EXCEPTION 'FAIL: 應拒絕 % 卻成功', c.patch USING ERRCODE = 'P0099';
    EXCEPTION
      WHEN SQLSTATE 'P0099' THEN RAISE;
      WHEN OTHERS THEN
        IF position(c.needle IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'FAIL: % 的錯誤訊息「%」沒有「%」', c.patch, SQLERRM, c.needle;
        END IF;
    END;
  END LOOP;
END $$;

-- 連錯 5 次 → 鎖住，連正確的後三碼也擋
DO $$
DECLARE
  base JSONB := '{"event_code":"t-roster","responder_id":"web-eeeeeeee-5555","roster_name":"測乙乙",
                  "attending":false}';
  j JSONB;
BEGIN
  FOR i IN 1..5 LOOP PERFORM event_survey_submit(base || '{"mobile_last3":"111"}'); END LOOP;
  BEGIN
    j := event_survey_submit(base || '{"mobile_last3":"321"}');
    RAISE EXCEPTION 'FAIL: 鎖定後仍可送出 %', j USING ERRCODE = 'P0099';
  EXCEPTION
    WHEN SQLSTATE 'P0099' THEN RAISE;
    WHEN OTHERS THEN
      IF position('太多次' IN SQLERRM) = 0 THEN RAISE EXCEPTION 'FAIL lock message: %', SQLERRM; END IF;
  END;
END $$;

-- 名單外的活動照舊：不帶 roster_name 也能送
DO $$ BEGIN
  IF NOT (event_survey_submit('{"event_code":"t-free","responder_id":"web-ffffffff-6666","contact_name":"王小明",
           "mobile":"0912345678","attending":false}') ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL free submit'; END IF;
END $$;

-- 統計：t-roster 有 4 筆回覆（測甲甲、測乙乙、測丙丙、列席貴賓，各 2 位出席 → 8 人），
-- 名單 3 人都回了；web-eeeeeeee 的 5 次錯誤沒有寫入回覆。以匿名身分呼叫。
DO $$
DECLARE j JSONB := event_survey_stats('t-roster');
BEGIN
  IF (j ->> 'replies')::int <> 4 OR (j ->> 'headcount')::int <> 8 OR (j ->> 'roster_total')::int <> 3
     OR (j ->> 'roster_replied')::int <> 3 OR (j ->> 'declined')::int <> 0 THEN
    RAISE EXCEPTION 'FAIL stats: %', j;
  END IF;
  IF j::text ~ '測|09[0-9]' THEN RAISE EXCEPTION 'FAIL stats leaks names or mobiles: %', j; END IF;
  IF event_survey_stats('nope') IS NOT NULL THEN RAISE EXCEPTION 'FAIL stats unknown event'; END IF;
END $$;

RESET ROLE;
DO $$
DECLARE n TEXT; v BOOLEAN; ln TEXT;
BEGIN
  SELECT line_display_name INTO ln FROM tada_event_survey_responses
   WHERE event_code = 't-roster' AND responder_id = 'U0123456789abcdef0123456789abcdef';
  IF ln IS DISTINCT FROM '阿甲🌾' THEN RAISE EXCEPTION 'FAIL line nickname kept: %', ln; END IF;
  SELECT mobile INTO n FROM tada_event_survey_responses WHERE event_code = 't-roster' AND roster_name = '測甲甲';
  IF n <> '0912345678' THEN RAISE EXCEPTION 'FAIL verified mobile from roster: %', n; END IF;
  SELECT mobile IS NULL INTO v FROM tada_event_survey_responses WHERE event_code = 't-roster' AND roster_name = '測丙丙';
  IF NOT v THEN RAISE EXCEPTION 'FAIL no-mobile stored null'; END IF;
END $$;

DO $$ BEGIN RAISE NOTICE 'tada_event_survey_roster_test: ALL PASSED'; END $$;
ROLLBACK;
