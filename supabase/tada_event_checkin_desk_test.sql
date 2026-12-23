-- ============================================================================
-- tada_event_checkin_desk.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 本機：先套 tada_event_checkin.sql、tada_event_checkin_desk.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_staff (email, role, name) VALUES ('desk-staff@example.test', 'staff', '測報到台')
ON CONFLICT (email) DO UPDATE SET role = 'staff', active = TRUE;
INSERT INTO tada_event_surveys (code, title, is_open) VALUES ('t-desk', '報到台測試', FALSE);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES ('t-desk', '測甲甲', '理事', 1), ('t-desk', '測乙乙', '列席', 2);
-- 報到時段已結束：報到台仍可報到
INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until)
VALUES ('t-desk', 'desk-key-1234567', now() - interval '3 hour', now() - interval '1 hour');
INSERT INTO tada_event_surveys (code, title, is_open) VALUES ('t-desk-nokey', '沒開報到', FALSE);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES ('t-desk-nokey', '測甲甲', '理事', 1);

SET LOCAL ROLE anon;
DO $$ BEGIN
  PERFORM event_checkin_desk('t-desk', '測甲甲', FALSE, NULL); RAISE EXCEPTION 'FAIL 0: anon 不應能用報到台';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"email":"nobody@example.test"}', true);
DO $$ BEGIN
  PERFORM event_checkin_desk('t-desk', '測甲甲', FALSE, NULL); RAISE EXCEPTION 'FAIL 1: 非後台人員不應能用報到台';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '請先登入%' THEN RAISE; END IF; END $$;

SELECT set_config('request.jwt.claims', '{"email":"DESK-staff@example.test"}', true);
DO $$ DECLARE r JSONB; BEGIN
  -- 2. 名單上的人：時段外也能報到；再點一次回 already
  r := event_checkin_desk('t-desk', '測甲甲', FALSE, NULL);
  IF NOT (r ->> 'ok')::boolean OR (r ->> 'already')::boolean OR r ->> 'method' <> 'desk' THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
  r := event_checkin_desk('t-desk', '測甲甲', FALSE, NULL);
  IF NOT (r ->> 'already')::boolean THEN RAISE EXCEPTION 'FAIL 2b: %', r; END IF;
  -- 3. 來賓
  r := event_checkin_desk('t-desk', '王來賓', TRUE, '某公司');
  IF NOT (r ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 3: %', r; END IF;
  -- 4. 不在名單、名單上的人用來賓、沒開報到的活動 → 擋下
  BEGIN PERFORM event_checkin_desk('t-desk', '路人', FALSE, NULL); RAISE EXCEPTION 'FAIL 4a';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%不在名單上%' THEN RAISE; END IF; END;
  BEGIN PERFORM event_checkin_desk('t-desk', '測乙乙', TRUE, NULL); RAISE EXCEPTION 'FAIL 4b';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%在名單上%' THEN RAISE; END IF; END;
  BEGIN PERFORM event_checkin_desk('t-desk-nokey', '測甲甲', FALSE, NULL); RAISE EXCEPTION 'FAIL 4c';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%沒有開啟報到%' THEN RAISE; END IF; END;
END $$;

-- 5. LINE 報到過的人，報到台點了回 already，不會重複
RESET ROLE;
INSERT INTO tada_event_checkins (event_code, name, kind, verified, responder_id) VALUES ('t-desk', '測乙乙', 'roster', TRUE, 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"email":"desk-staff@example.test"}', true);
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin_desk('t-desk', '測乙乙', FALSE, NULL);
  IF NOT (r ->> 'already')::boolean OR r ->> 'method' <> 'line' THEN RAISE EXCEPTION 'FAIL 5: %', r; END IF;
END $$;
RESET ROLE;

-- 6. 紀錄內容
DO $$ DECLARE n INT; BEGIN
  SELECT count(*) INTO n FROM tada_event_checkins
   WHERE event_code = 't-desk' AND name = '測甲甲' AND method = 'desk' AND verified
     AND checked_by = 'desk-staff@example.test' AND responder_id = 'desk:' || md5('測甲甲');
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 6: 報到台紀錄不完整'; END IF;
  SELECT count(*) INTO n FROM tada_event_checkins WHERE event_code = 't-desk' AND name = '測乙乙' AND method = 'line';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 6b: LINE 報到預設 method 應為 line'; END IF;
END $$;

SELECT 'tada_event_checkin_desk_test: 全部通過' AS result;
ROLLBACK;
