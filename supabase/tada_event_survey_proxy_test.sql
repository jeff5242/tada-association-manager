-- ============================================================================
-- tada_event_survey_proxy.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 本機：先套 tada_auth_roles.sql、tada_event_survey.sql、tada_event_survey_roster.sql、
--       tada_event_survey_proxy.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_event_surveys (code, title, hsr_station, is_open, max_headcount)
VALUES ('t-proxy', '代填測試', '台中', TRUE, 5);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES
  ('t-proxy', '測秘書', '秘書長', 1),
  ('t-proxy', '測副秘', '副秘書長', 2),
  ('t-proxy', '測理事', '理事', 3),
  ('t-proxy', '測監事', '監事', 4),
  ('t-proxy', '測無機', '理事', 5);
INSERT INTO tada_members (name, mobile) VALUES
  ('測秘書', '0911-111-111'), ('測副秘', '0922-222-222'),
  ('測理事', '0933-333-333'), ('測監事', '0944-444-444');

SET LOCAL ROLE anon;

-- 1. 非秘書處不能代填
DO $$ BEGIN
  PERFORM event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測理事","roster_name":"測監事","mobile_last3":"333","attending":false}');
  RAISE EXCEPTION 'FAIL: 理事不應能代填';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '只有秘書處%' THEN RAISE; END IF;
END $$;

-- 2. 代填人後三碼錯 → ok:false，留下失敗紀錄（失敗算在代填人名下）
DO $$ DECLARE r JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測理事","mobile_last3":"999","attending":false,"line_display_name":"秘書LINE"}');
  IF (r ->> 'ok')::boolean OR r ->> 'error' NOT LIKE '代填人的手機後三碼%' THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
  IF event_survey_proxy_me('t-proxy', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') IS NOT NULL THEN RAISE EXCEPTION 'FAIL 2: 不應已是代填人'; END IF;
END $$;

-- 3. 代填人後三碼對 → 成功，記錄代填人、LINE 帳號、暱稱；不記被代填人手機
DO $$ DECLARE r JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測理事","mobile_last3":"111","attending":true,"headcount":1,"attendee_names":["測理事"],"line_display_name":"秘書LINE"}');
  IF NOT (r ->> 'ok')::boolean OR r ->> 'proxy_by' <> '測秘書' THEN RAISE EXCEPTION 'FAIL 3: %', r; END IF;
  IF event_survey_proxy_me('t-proxy', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') <> '測秘書' THEN RAISE EXCEPTION 'FAIL 3: proxy_me'; END IF;
END $$;

-- 4. 已驗證的代填人再代填別人：不必再輸入後三碼；無手機的人也能代填
DO $$ DECLARE r JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測無機","attending":false,"line_display_name":"秘書LINE"}');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 4: %', r; END IF;
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測監事","attending":false,"line_display_name":"秘書LINE"}');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 4b: %', r; END IF;
END $$;

-- 5. 別的 LINE 帳號冒用秘書姓名、沒輸入後三碼 → 擋下
DO $$ DECLARE r JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","proxy":true,"proxy_name":"測秘書","roster_name":"測理事","attending":false}');
  IF (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 5: 冒用者不應通過 %', r; END IF;
  IF event_survey_proxy_get('t-proxy', 'Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', '測理事') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL 5: 未驗證者不應讀到代填內容';
  END IF;
END $$;

-- 6. 副秘書長修改同一人的代填 → 更新同一筆，記錄改成最後代填的人與 LINE
DO $$ DECLARE r JSONB; g JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Ucccccccccccccccccccccccccccccccc","proxy":true,"proxy_name":"測副秘","roster_name":"測理事","mobile_last3":"222","attending":true,"headcount":2,"attendee_names":["測理事","隨行"],"line_display_name":"副秘LINE"}');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 6: %', r; END IF;
  g := event_survey_proxy_get('t-proxy', 'Ucccccccccccccccccccccccccccccccc', '測理事');
  IF (g -> 'response' ->> 'headcount')::int <> 2 OR g -> 'response' ->> 'proxy_by' <> '測副秘'
     OR (g ->> 'self_replied')::boolean THEN RAISE EXCEPTION 'FAIL 6: %', g; END IF;
END $$;

-- 7. 不能代填自己
DO $$ BEGIN
  PERFORM event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測秘書","attending":false}');
  RAISE EXCEPTION 'FAIL: 不應能代填自己';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '回報自己%' THEN RAISE; END IF;
END $$;

-- 8. 本人自己回覆 → 代填那筆被刪掉，以本人為準；之後不能再代填
DO $$ DECLARE r JSONB; s JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Udddddddddddddddddddddddddddddddd","roster_name":"測理事","mobile_last3":"333","attending":false,"line_display_name":"理事LINE"}');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 8: %', r; END IF;
  s := event_survey_stats('t-proxy');
  -- 測理事（本人）＋測無機、測監事（代填）＝3 筆，名單已回覆 3 位
  IF (s ->> 'replies')::int <> 3 OR (s ->> 'roster_replied')::int <> 3 THEN RAISE EXCEPTION 'FAIL 8 stats: %', s; END IF;
  IF NOT (event_survey_proxy_get('t-proxy', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '測理事') ->> 'self_replied')::boolean THEN
    RAISE EXCEPTION 'FAIL 8: self_replied 應為 true';
  END IF;
END $$;
DO $$ BEGIN
  PERFORM event_survey_submit('{"event_code":"t-proxy","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","proxy":true,"proxy_name":"測秘書","roster_name":"測理事","attending":false}');
  RAISE EXCEPTION 'FAIL: 本人已回覆後不應能代填';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%本人已經回覆過了%' THEN RAISE; END IF;
END $$;

-- 9. 秘書長先自己驗證回覆 → 不必另外輸入後三碼就能代填
DO $$ DECLARE r JSONB; BEGIN
  r := event_survey_submit('{"event_code":"t-proxy","responder_id":"Ueeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","roster_name":"測副秘","mobile_last3":"222","attending":false}');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 9a: %', r; END IF;
  IF event_survey_proxy_me('t-proxy', 'Ueeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee') <> '測副秘' THEN RAISE EXCEPTION 'FAIL 9: proxy_me'; END IF;
END $$;

RESET ROLE;

-- 10. 資料表上的來源紀錄
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_survey_responses
   WHERE event_code = 't-proxy' AND roster_name = '測監事' AND proxy_by = '測秘書'
     AND proxy_rid = 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' AND line_display_name = '秘書LINE'
     AND mobile IS NULL AND NOT verified AND via_line AND responder_id = 'proxy:' || md5('測監事');
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 10: 代填來源紀錄不完整'; END IF;
  SELECT count(*) INTO n FROM tada_event_survey_responses WHERE event_code = 't-proxy' AND roster_name = '測理事';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 10: 測理事應只剩本人那筆，實際 %', n; END IF;
END $$;

SELECT 'tada_event_survey_proxy_test: 全部通過' AS result;
ROLLBACK;
