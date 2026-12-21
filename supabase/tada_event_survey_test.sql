-- ============================================================================
-- tada_event_survey.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 任一斷言失敗會 RAISE，psql 加 -v ON_ERROR_STOP=1 時以非 0 結束。
-- 本機：先套 tada_auth_roles.sql 與 tada_event_survey.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_event_surveys (code, title, date_text, venue, hsr_station, is_open, max_headcount)
VALUES ('t-open', '測試活動', '2027/1/1（五）', '測試會館', '台中', TRUE, 5),
       ('t-closed', '已關閉活動', '', '', NULL, FALSE, 5),
       ('t-nohsr', '無接送活動', '', '', NULL, TRUE, 5),
       ('t-late', '過期活動', '', '', '台中', TRUE, 5);
UPDATE tada_event_surveys SET deadline = now() - interval '1 minute' WHERE code = 't-late';
-- 讓 t-open 成為「最新一場開放中」
UPDATE tada_event_surveys SET created_at = now() + interval '1 second' WHERE code = 't-open';

SET LOCAL ROLE anon;

-- 匿名者不能直接讀表
DO $$ BEGIN
  PERFORM 1 FROM tada_event_survey_responses;
  RAISE EXCEPTION 'FAIL: anon 不應能讀 responses';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
DO $$ BEGIN
  PERFORM 1 FROM tada_event_surveys;
  RAISE EXCEPTION 'FAIL: anon 不應能讀 surveys';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;

DO $$
DECLARE
  j JSONB;

  base JSONB := '{"event_code":"t-open","responder_id":"U0123456789abcdef0123456789abcdef",
                  "contact_name":"王小明","org":"測試農場","mobile":"0912-345-678",
                  "attending":true,"headcount":2,"attendee_names":["王小明","李小華"],
                  "hsr_pickup":true,"hsr_count":2,"hsr_arrival":"0815 車次 09:42 抵達"}';
BEGIN
  -- info：空白代碼取最新一場開放中的
  j := event_survey_info('');
  IF j ->> 'code' <> 't-open' THEN RAISE EXCEPTION 'FAIL info default: %', j; END IF;
  IF (j ->> 'accepting')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL info accepting: %', j; END IF;
  IF (event_survey_info('t-late') ->> 'accepting')::boolean THEN RAISE EXCEPTION 'FAIL late accepting'; END IF;
  IF event_survey_info('nope') IS NOT NULL THEN RAISE EXCEPTION 'FAIL info unknown'; END IF;

  -- 正常送出
  j := event_survey_submit(base);
  IF (j ->> 'ok')::boolean IS NOT TRUE OR (j ->> 'hsr_count')::int <> 2 THEN RAISE EXCEPTION 'FAIL submit: %', j; END IF;
  j := event_survey_mine('t-open', 'U0123456789abcdef0123456789abcdef');
  IF j ->> 'mobile' <> '0912345678' THEN RAISE EXCEPTION 'FAIL mobile normalised: %', j; END IF;
  IF j -> 'attendee_names' <> '["王小明","李小華"]'::jsonb THEN RAISE EXCEPTION 'FAIL names: %', j; END IF;

  -- 再送一次＝更新同一筆，改成不出席：人數、姓名、接送全部歸零
  j := event_survey_submit(base || '{"attending":false}');
  j := event_survey_mine('t-open', 'U0123456789abcdef0123456789abcdef');
  IF (j ->> 'attending')::boolean OR (j ->> 'headcount')::int <> 0
     OR jsonb_array_length(j -> 'attendee_names') <> 0 OR (j ->> 'hsr_pickup')::boolean THEN
    RAISE EXCEPTION 'FAIL decline resets: %', j;
  END IF;

  -- 別人的 rid 讀不到這一筆
  IF event_survey_mine('t-open', 'web-someone-else-0000') IS NOT NULL THEN RAISE EXCEPTION 'FAIL mine isolation'; END IF;

  -- 無接送活動：送了接送也不存
  j := event_survey_submit(base || '{"event_code":"t-nohsr"}');
  IF (event_survey_mine('t-nohsr', 'U0123456789abcdef0123456789abcdef') ->> 'hsr_pickup')::boolean THEN
    RAISE EXCEPTION 'FAIL nohsr stored pickup';
  END IF;
END $$;

-- 每一種應被拒絕的輸入（錯誤訊息要含指定字樣）
CREATE TEMP TABLE IF NOT EXISTS _cases (payload_patch JSONB, needle TEXT) ON COMMIT DROP;
RESET ROLE;
GRANT ALL ON _cases TO anon;
INSERT INTO _cases VALUES
  ('{"event_code":"t-closed"}', '已截止'),
  ('{"event_code":"t-late"}', '已截止'),
  ('{"event_code":"nope"}', '找不到'),
  ('{"responder_id":"short"}', '尚未載入'),
  ('{"contact_name":"  "}', '聯絡人姓名'),
  ('{"mobile":"02-2371-1050"}', '手機號碼'),
  ('{"headcount":0}', '出席人數'),
  ('{"headcount":6,"attendee_names":["a","b","c","d","e","f"]}', '出席人數'),
  ('{"headcount":3}', '數量'),
  ('{"attendee_names":["王小明"," "]}', '每一位'),
  ('{"hsr_count":3}', '接送人數'),
  ('{"hsr_count":0}', '接送人數'),
  ('{"hsr_arrival":""}', '車次或時間'),
  ('{"headcount":"abc"}', '格式不正確');
SET LOCAL ROLE anon;

DO $$
DECLARE
  c RECORD;
  base JSONB := '{"event_code":"t-open","responder_id":"web-11111111-2222","contact_name":"陳大文",
                  "mobile":"0987654321","attending":true,"headcount":2,"attendee_names":["陳大文","陳小文"],
                  "hsr_pickup":true,"hsr_count":1,"hsr_arrival":"10:12 抵達"}';
  n INT := 0;
BEGIN
  FOR c IN SELECT * FROM _cases LOOP
    BEGIN
      PERFORM event_survey_submit(base || c.payload_patch);
      RAISE EXCEPTION 'FAIL: 應拒絕 % 卻成功', c.payload_patch USING ERRCODE = 'P0099';
    EXCEPTION
      WHEN SQLSTATE 'P0099' THEN RAISE;
      WHEN OTHERS THEN
        IF position(c.needle IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'FAIL: % 的錯誤訊息「%」沒有「%」', c.payload_patch, SQLERRM, c.needle;
        END IF;
        n := n + 1;
    END;
  END LOOP;
  RAISE NOTICE 'rejection cases passed: %', n;
END $$;

-- staff 登入後可讀回覆；一般登入者讀不到
RESET ROLE;
INSERT INTO tada_staff (email, role) VALUES ('staff@test.local', 'staff') ON CONFLICT DO NOTHING;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"email":"staff@test.local"}', true);
DO $$ BEGIN
  IF (SELECT count(*) FROM tada_event_survey_responses) < 2 THEN RAISE EXCEPTION 'FAIL staff read'; END IF;
END $$;
SELECT set_config('request.jwt.claims', '{"email":"nobody@test.local"}', true);
DO $$ BEGIN
  IF (SELECT count(*) FROM tada_event_survey_responses) <> 0 THEN RAISE EXCEPTION 'FAIL non-staff read'; END IF;
END $$;

DO $$ BEGIN RAISE NOTICE 'tada_event_survey_test: ALL PASSED'; END $$;
ROLLBACK;
