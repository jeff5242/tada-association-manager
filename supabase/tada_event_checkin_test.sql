-- ============================================================================
-- tada_event_checkin.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 本機：先套 tada_auth_roles.sql、tada_event_survey.sql、tada_event_survey_roster.sql、
--       tada_event_survey_proxy.sql、tada_event_checkin.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_event_surveys (code, title, is_open, max_headcount) VALUES ('t-ck', '報到測試', TRUE, 5);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES
  ('t-ck', '測甲甲', '理事長', 1), ('t-ck', '測乙乙', '理事', 2), ('t-ck', '測丙丙', '監事', 3);
INSERT INTO tada_members (name, mobile) VALUES ('測甲甲', '0912-345-678'), ('測乙乙', '0987-654-321');
-- 報到碼：一組在時段內、一組還沒開始、一組已結束
INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until)
VALUES ('t-ck', 'key-open-123456', now() - interval '1 hour', now() + interval '1 hour');
INSERT INTO tada_event_surveys (code, title, is_open) VALUES ('t-ck-early', '未開始', TRUE), ('t-ck-late', '已結束', TRUE);
INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until) VALUES
  ('t-ck-early', 'key-early-123456', now() + interval '1 hour', now() + interval '2 hour'),
  ('t-ck-late',  'key-late-1234567', now() - interval '2 hour', now() - interval '1 hour');
-- 測甲甲先用 LINE A 在出席調查驗證過
INSERT INTO tada_event_survey_responses (event_code, responder_id, via_line, contact_name, attending, headcount,
  attendee_names, hsr_pickup, hsr_count, roster_name, verified)
VALUES ('t-ck', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', TRUE, '測甲甲', TRUE, 1, '{測甲甲}', FALSE, 0, '測甲甲', TRUE);

SET LOCAL ROLE anon;

-- 0. anon 不能讀報到碼、報到紀錄，也不能呼叫內部函式
-- （有資料表權限時 RLS 擋成 0 筆；沒有權限時直接報錯，兩種都算通過）
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkin_keys;
  IF n > 0 THEN RAISE EXCEPTION 'FAIL 0: anon 不應能讀報到碼'; END IF;
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
DO $$ BEGIN
  PERFORM tada_checkin_key_state('t-ck', 'key-open-123456'); RAISE EXCEPTION 'FAIL 0: anon 不應能呼叫 key_state';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;

-- 1. 報到碼錯、未開始、已結束 → 不給名單、不能報到
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin_info('t-ck', 'wrong-key-0000', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  IF (r ->> 'ok')::boolean OR r ->> 'reason' <> 'bad_key' OR r ? 'roster' THEN RAISE EXCEPTION 'FAIL 1a: %', r; END IF;
  r := event_checkin_info('t-ck-early', 'key-early-123456', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  IF r ->> 'reason' <> 'not_yet' OR r ->> 'valid_from' IS NULL THEN RAISE EXCEPTION 'FAIL 1b: %', r; END IF;
  r := event_checkin_info('t-ck-late', 'key-late-1234567', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  IF r ->> 'reason' <> 'closed' THEN RAISE EXCEPTION 'FAIL 1c: %', r; END IF;
  r := event_checkin('{"event_code":"t-ck","key":"wrong-key-0000","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"測甲甲"}');
  IF (r ->> 'ok')::boolean OR r ->> 'error' NOT LIKE '%無效%' THEN RAISE EXCEPTION 'FAIL 1d: %', r; END IF;
  r := event_checkin('{"event_code":"t-ck","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"測甲甲"}');
  IF (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 1e: 沒帶報到碼不應通過 %', r; END IF;
END $$;

-- 2. 報到碼對：給名單，認得已驗證的 LINE 帳號
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin_info('t-ck', 'key-open-123456', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  IF NOT (r ->> 'ok')::boolean OR r ->> 'me' <> '測甲甲' OR jsonb_array_length(r -> 'roster') <> 3 OR r -> 'done' <> 'null'::jsonb
    THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
END $$;

-- 3. 已驗證的 LINE 帳號一鍵報到（不用後三碼）；再按一次回 already
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"測甲甲","line_display_name":"甲LINE"}');
  IF NOT (r ->> 'ok')::boolean OR NOT (r ->> 'verified')::boolean OR (r ->> 'already')::boolean THEN RAISE EXCEPTION 'FAIL 3: %', r; END IF;
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"測乙乙"}');
  IF NOT (r ->> 'already')::boolean OR r ->> 'name' <> '測甲甲' THEN RAISE EXCEPTION 'FAIL 3b: 同一 LINE 不應能再報到別人 %', r; END IF;
  r := event_checkin_info('t-ck', 'key-open-123456', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  IF r -> 'done' ->> 'name' <> '測甲甲' OR NOT (r -> 'checked_in_names') ? '測甲甲' THEN RAISE EXCEPTION 'FAIL 3c: %', r; END IF;
END $$;

-- 4. 別的 LINE 帳號報到已報到的人 → 擋下
DO $$ BEGIN
  PERFORM event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"測甲甲","mobile_last3":"678"}');
  RAISE EXCEPTION 'FAIL 4: 不應能重複報到同一人';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%已經在%報到了%' THEN RAISE; END IF;
END $$;

-- 5. 沒驗證過：要後三碼；錯 → ok:false；對 → 報到且 verified
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"測乙乙"}');
  IF (r ->> 'ok')::boolean OR r ->> 'error' NOT LIKE '手機後三碼%' THEN RAISE EXCEPTION 'FAIL 5a: %', r; END IF;
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"測乙乙","mobile_last3":"000"}');
  IF (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 5b: %', r; END IF;
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"測乙乙","mobile_last3":"321"}');
  IF NOT (r ->> 'ok')::boolean OR NOT (r ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL 5c: %', r; END IF;
END $$;

-- 6. 名冊沒手機的人：可以報到，標未驗證
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ucccccccccccccccccccccccccccccccc","name":"測丙丙"}');
  IF NOT (r ->> 'ok')::boolean OR (r ->> 'verified')::boolean THEN RAISE EXCEPTION 'FAIL 6: %', r; END IF;
END $$;

-- 7. 不在名單的名字不能用理監事身分報到
DO $$ BEGIN
  PERFORM event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Udddddddddddddddddddddddddddddddd","name":"路人"}');
  RAISE EXCEPTION 'FAIL 7';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '請從名單選擇%' THEN RAISE; END IF; END $$;

-- 8. 來賓：可報到；同名擋下；名單上的人不能用來賓身分
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Udddddddddddddddddddddddddddddddd","guest":true,"name":"王來賓","org":"某公司"}');
  IF NOT (r ->> 'ok')::boolean OR r ->> 'kind' <> 'guest' THEN RAISE EXCEPTION 'FAIL 8: %', r; END IF;
END $$;
DO $$ BEGIN
  PERFORM event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ueeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","guest":true,"name":"王來賓"}');
  RAISE EXCEPTION 'FAIL 8b';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%已經報到過了%' THEN RAISE; END IF; END $$;
DO $$ BEGIN
  PERFORM event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Ueeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","guest":true,"name":"測乙乙"}');
  RAISE EXCEPTION 'FAIL 8c';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%在理監事名單上%' THEN RAISE; END IF; END $$;

-- 9. 錯 5 次鎖住（另一個人，避免受前面影響）
RESET ROLE;
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES ('t-ck', '測丁丁', '理事', 4);
INSERT INTO tada_members (name, mobile) VALUES ('測丁丁', '0911-000-111');
SET LOCAL ROLE anon;
DO $$ DECLARE r JSONB; i INT; BEGIN
  FOR i IN 1..5 LOOP
    r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Uffffffffffffffffffffffffffffffff","name":"測丁丁","mobile_last3":"999"}');
  END LOOP;
  BEGIN
    r := event_checkin('{"event_code":"t-ck","key":"key-open-123456","responder_id":"Uffffffffffffffffffffffffffffffff","name":"測丁丁","mobile_last3":"111"}');
    RAISE EXCEPTION 'FAIL 9: 錯 5 次後不應能報到 %', r;
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%錯誤太多次%' THEN RAISE; END IF; END;
END $$;

DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkins;
  IF n > 0 THEN RAISE EXCEPTION 'FAIL 9b: anon 不應能讀報到紀錄'; END IF;
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;

RESET ROLE;

-- 10. 資料表上的紀錄
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkins WHERE event_code = 't-ck';
  IF n <> 4 THEN RAISE EXCEPTION 'FAIL 10: 應有 4 筆報到，實際 %', n; END IF;
  SELECT count(*) INTO n FROM tada_event_checkins
   WHERE event_code = 't-ck' AND name = '測甲甲' AND verified AND line_display_name = '甲LINE'
     AND responder_id = 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' AND kind = 'roster';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 10b: 測甲甲報到紀錄不完整'; END IF;
  SELECT count(*) INTO n FROM tada_event_checkins WHERE event_code = 't-ck' AND name = '王來賓' AND org = '某公司' AND NOT verified;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 10c: 來賓紀錄不完整'; END IF;
END $$;

-- 11. 後台：staff 讀得到報到碼與報到紀錄、可以取消報到；非 staff 的登入者什麼都看不到
INSERT INTO tada_staff (email, role, name) VALUES ('ck-staff@example.test', 'staff', '測工作人員')
ON CONFLICT (email) DO UPDATE SET role = 'staff', active = TRUE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"email":"nobody@example.test"}', true);
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkins; IF n > 0 THEN RAISE EXCEPTION 'FAIL 11a: 非 staff 不應看到報到紀錄'; END IF;
  SELECT count(*) INTO n FROM tada_event_checkin_keys; IF n > 0 THEN RAISE EXCEPTION 'FAIL 11a: 非 staff 不應看到報到碼'; END IF;
  DELETE FROM tada_event_checkins WHERE event_code = 't-ck'; GET DIAGNOSTICS n = ROW_COUNT;
  IF n > 0 THEN RAISE EXCEPTION 'FAIL 11a: 非 staff 不應能取消報到'; END IF;
END $$;
SELECT set_config('request.jwt.claims', '{"email":"ck-staff@example.test"}', true);
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkins WHERE event_code = 't-ck'; IF n <> 4 THEN RAISE EXCEPTION 'FAIL 11b: staff 應看到 4 筆，實際 %', n; END IF;
  SELECT count(*) INTO n FROM tada_event_checkin_keys WHERE event_code = 't-ck'; IF n <> 1 THEN RAISE EXCEPTION 'FAIL 11b: staff 應看到報到碼'; END IF;
  DELETE FROM tada_event_checkins WHERE event_code = 't-ck' AND name = '測丙丙'; GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 11c: staff 應能取消報到'; END IF;
END $$;
RESET ROLE;

-- 12. 合作意向（選填）：勾選才記錄版本與時間；不勾為 NULL
SET LOCAL ROLE anon;
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin(jsonb_build_object('event_code','t-ck','key','key-open-123456','responder_id','Uintent1aaaaaaaaaaaaaaaaaaaaaaaaa',
         'guest',true,'name','意向來賓','org','某公司','partner_intent',true));
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 12a: %', r; END IF;
  r := event_checkin(jsonb_build_object('event_code','t-ck','key','key-open-123456','responder_id','Uintent2aaaaaaaaaaaaaaaaaaaaaaaaa',
         'guest',true,'name','沒勾來賓'));
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 12b: %', r; END IF;
END $$;
RESET ROLE;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM tada_event_checkins WHERE event_code='t-ck' AND name='意向來賓'
                  AND partner_intent_version = 'milk-intent-v1' AND partner_intent_at IS NOT NULL) THEN RAISE EXCEPTION 'FAIL 12c: 勾選應記錄版本'; END IF;
  IF NOT EXISTS (SELECT 1 FROM tada_event_checkins WHERE event_code='t-ck' AND name='沒勾來賓'
                  AND partner_intent_version IS NULL AND partner_intent_at IS NULL) THEN RAISE EXCEPTION 'FAIL 12d: 沒勾不應記錄'; END IF;
END $$;

SELECT 'tada_event_checkin_test: 全部通過' AS result;
ROLLBACK;
