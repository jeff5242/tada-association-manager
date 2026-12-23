-- ============================================================================
-- tada_event_checkin_admin.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- 本機：先套 tada_event_checkin.sql、tada_event_checkin_admin.sql，再跑本檔。
-- ============================================================================
BEGIN;

INSERT INTO tada_staff (email, role, name) VALUES
  ('ck-admin@example.test', 'admin', '測管理者'), ('ck-staff2@example.test', 'staff', '測工作人員')
ON CONFLICT (email) DO UPDATE SET role = EXCLUDED.role, active = TRUE;
INSERT INTO tada_event_surveys (code, title, is_open) VALUES ('t-cka-survey', '既有出席調查', FALSE);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES ('t-cka-survey', '測甲甲', '理事', 1);

SET LOCAL ROLE anon;
DO $$ BEGIN
  PERFORM event_checkin_overview(); RAISE EXCEPTION 'FAIL 0: anon 不應能呼叫 overview';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
DO $$ BEGIN
  PERFORM event_checkin_create('{"title":"x","valid_from":"2026-01-01T00:00:00Z","valid_until":"2026-01-01T01:00:00Z"}');
  RAISE EXCEPTION 'FAIL 0: anon 不應能建立';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
-- 1. 工作人員：可以看 overview，不能建立、不能改
SELECT set_config('request.jwt.claims', '{"email":"ck-staff2@example.test"}', true);
DO $$ BEGIN
  PERFORM event_checkin_overview();
  BEGIN
    PERFORM event_checkin_create('{"title":"x","valid_from":"2026-01-01T00:00:00Z","valid_until":"2026-01-01T01:00:00Z"}');
    RAISE EXCEPTION 'FAIL 1: 工作人員不應能建立';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '只有管理者%' THEN RAISE; END IF; END;
END $$;
-- 非後台人員連 overview 都不行
SELECT set_config('request.jwt.claims', '{"email":"nobody@example.test"}', true);
DO $$ BEGIN
  PERFORM event_checkin_overview(); RAISE EXCEPTION 'FAIL 1b';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '請先登入%' THEN RAISE; END IF; END $$;

-- 2. 管理者建立新活動（含名單、重複姓名只留一位）
SELECT set_config('request.jwt.claims', '{"email":"ck-admin@example.test"}', true);
DO $$ DECLARE r JSONB; v_code TEXT; n INT; BEGIN
  r := event_checkin_create('{"title":"測試大會","date_text":"3/12 14:00","venue":"台中","valid_from":"2026-03-12T05:00:00Z","valid_until":"2026-03-12T10:00:00Z",
    "roster":[{"name":"王一","role":"理事"},{"name":"李二","role":"列席"},{"name":"王一","role":"理事"}]}');
  v_code := r ->> 'code';
  IF v_code !~ '^ck-[0-9]{6}-[0-9a-f]{4}$' OR (r ->> 'roster_count')::int <> 2 THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
  SELECT count(*) INTO n FROM tada_event_surveys WHERE code = v_code AND NOT is_open AND title = '測試大會';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 2b: 活動應建立且不開放出席調查'; END IF;
  SELECT count(*) INTO n FROM tada_event_checkin_keys WHERE event_code = v_code AND char_length(token) = 20;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 2c: 應產生報到碼'; END IF;
  PERFORM set_config('test.code', v_code, true);
END $$;

-- 3. 沒有名單的活動也能建立；來賓可報到
DO $$ DECLARE r JSONB; c JSONB; v_tok TEXT; BEGIN
  r := event_checkin_create(jsonb_build_object('title','無名單活動','valid_from', now() - interval '1 hour','valid_until', now() + interval '1 hour'));
  IF (r ->> 'roster_count')::int <> 0 THEN RAISE EXCEPTION 'FAIL 3: %', r; END IF;
  SELECT token INTO v_tok FROM tada_event_checkin_keys WHERE event_code = r ->> 'code';
  c := event_checkin(jsonb_build_object('event_code', r ->> 'code', 'key', v_tok, 'responder_id', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'guest', true, 'name', '路人甲', 'org', '某農場'));
  IF NOT (c ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 3b: %', c; END IF;
END $$;

-- 4. 替既有出席調查加報到；同一場不能加第二次
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin_create('{"existing_code":"t-cka-survey","valid_from":"2026-03-12T05:00:00Z","valid_until":"2026-03-12T10:00:00Z"}');
  IF r ->> 'code' <> 't-cka-survey' OR (r ->> 'roster_count')::int <> 1 THEN RAISE EXCEPTION 'FAIL 4: %', r; END IF;
  BEGIN
    PERFORM event_checkin_create('{"existing_code":"t-cka-survey","valid_from":"2026-03-12T05:00:00Z","valid_until":"2026-03-12T10:00:00Z"}');
    RAISE EXCEPTION 'FAIL 4b';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%已經有報到%' THEN RAISE; END IF; END;
END $$;

-- 5. 檢查輸入：沒名稱、時間顛倒、超過 7 天
DO $$ BEGIN
  BEGIN PERFORM event_checkin_create('{"title":"","valid_from":"2026-03-12T05:00:00Z","valid_until":"2026-03-12T10:00:00Z"}'); RAISE EXCEPTION 'FAIL 5a';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '請填活動名稱%' THEN RAISE; END IF; END;
  BEGIN PERFORM event_checkin_create('{"title":"x","valid_from":"2026-03-12T10:00:00Z","valid_until":"2026-03-12T05:00:00Z"}'); RAISE EXCEPTION 'FAIL 5b';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%必須晚於%' THEN RAISE; END IF; END;
  BEGIN PERFORM event_checkin_create('{"title":"x","valid_from":"2026-03-01T00:00:00Z","valid_until":"2026-03-12T05:00:00Z"}'); RAISE EXCEPTION 'FAIL 5c';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%最長 7 天%' THEN RAISE; END IF; END;
END $$;

-- 6. 調整時段與換新報到碼：舊碼立即失效
DO $$ DECLARE v_code TEXT := current_setting('test.code'); v_old TEXT; v_new TEXT; r JSONB; BEGIN
  SELECT token INTO v_old FROM tada_event_checkin_keys WHERE event_code = v_code;
  r := event_checkin_set_key(v_code, now() - interval '1 hour', now() + interval '1 hour', FALSE);
  SELECT token INTO v_new FROM tada_event_checkin_keys WHERE event_code = v_code;
  IF v_new <> v_old THEN RAISE EXCEPTION 'FAIL 6a: 只改時段不應換碼'; END IF;
  IF NOT (event_checkin_info(v_code, v_old, 'Uzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz') ->> 'ok')::boolean THEN RAISE EXCEPTION 'FAIL 6b: 改時段後應在報到中'; END IF;
  r := event_checkin_set_key(v_code, now() - interval '1 hour', now() + interval '1 hour', TRUE);
  SELECT token INTO v_new FROM tada_event_checkin_keys WHERE event_code = v_code;
  IF v_new = v_old OR event_checkin_info(v_code, v_old, 'Uzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz') ->> 'reason' <> 'bad_key' THEN RAISE EXCEPTION 'FAIL 6c: 換新後舊碼應失效'; END IF;
END $$;

-- 7. overview 統計
DO $$ DECLARE o JSONB; e JSONB; BEGIN
  o := event_checkin_overview();
  SELECT x INTO e FROM jsonb_array_elements(o) x WHERE x ->> 'title' = '無名單活動';
  IF (e ->> 'guests_in')::int <> 1 OR (e ->> 'roster_total')::int <> 0 THEN RAISE EXCEPTION 'FAIL 7: %', e; END IF;
  SELECT x INTO e FROM jsonb_array_elements(o) x WHERE x ->> 'code' = current_setting('test.code');
  IF (e ->> 'roster_total')::int <> 2 THEN RAISE EXCEPTION 'FAIL 7b: %', e; END IF;
END $$;

-- 8. 工作人員不能改時段
SELECT set_config('request.jwt.claims', '{"email":"ck-staff2@example.test"}', true);
DO $$ BEGIN
  PERFORM event_checkin_set_key(current_setting('test.code'), now(), now() + interval '1 hour', TRUE); RAISE EXCEPTION 'FAIL 8';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '只有管理者%' THEN RAISE; END IF; END $$;
RESET ROLE;

SELECT 'tada_event_checkin_admin_test: 全部通過' AS result;
ROLLBACK;
