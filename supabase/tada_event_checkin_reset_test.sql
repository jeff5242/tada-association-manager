-- ============================================================================
-- tada_event_checkin_reset.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- ============================================================================
BEGIN;
INSERT INTO tada_staff (email, role, name) VALUES ('reset-admin@example.test', 'admin', '測管理'), ('reset-staff@example.test', 'staff', '測人員')
ON CONFLICT (email) DO UPDATE SET role = EXCLUDED.role, active = TRUE;
INSERT INTO tada_event_surveys (code, title, is_open) VALUES ('t-reset', '清除測試', FALSE), ('t-reset-b', '別場活動', FALSE);
INSERT INTO tada_event_checkin_keys (event_code, token, valid_from, valid_until) VALUES
  ('t-reset', 'reset-key-123456', now() - interval '1 hour', now() + interval '1 hour'),
  ('t-reset-b', 'reset-key-b23456', now() - interval '1 hour', now() + interval '1 hour');
INSERT INTO tada_event_checkins (event_code, name, kind, verified, responder_id, method) VALUES
  ('t-reset', '測甲甲', 'roster', TRUE, 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'line'),
  ('t-reset', '測來賓', 'guest', TRUE, 'desk:' || md5('測來賓'), 'desk'),
  ('t-reset-b', '測乙乙', 'roster', TRUE, 'Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', 'line');

SET LOCAL ROLE anon;
DO $$ BEGIN
  PERFORM event_checkin_reset('t-reset'); RAISE EXCEPTION 'FAIL 0: anon 不應能清除';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"email":"reset-staff@example.test"}', true);
DO $$ BEGIN
  PERFORM event_checkin_reset('t-reset'); RAISE EXCEPTION 'FAIL 1: 一般人員不應能清除';
EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '只有管理者%' THEN RAISE; END IF; END $$;

SELECT set_config('request.jwt.claims', '{"email":"reset-admin@example.test"}', true);
DO $$ DECLARE r JSONB; BEGIN
  r := event_checkin_reset('t-reset');
  IF (r ->> 'deleted')::int <> 2 THEN RAISE EXCEPTION 'FAIL 2: %', r; END IF;
  r := event_checkin_reset('t-reset');
  IF (r ->> 'deleted')::int <> 0 THEN RAISE EXCEPTION 'FAIL 2b: %', r; END IF;
  BEGIN PERFORM event_checkin_reset('t-no-such'); RAISE EXCEPTION 'FAIL 3';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%沒有開啟報到%' THEN RAISE; END IF; END;
END $$;
RESET ROLE;

DO $$ BEGIN
  IF (SELECT count(*) FROM tada_event_checkins WHERE event_code = 't-reset-b') <> 1 THEN RAISE EXCEPTION 'FAIL 4: 別場活動的紀錄不應被清除'; END IF;
  IF (SELECT count(*) FROM tada_event_checkin_keys WHERE event_code = 't-reset') <> 1 THEN RAISE EXCEPTION 'FAIL 5: QR Code 不應被刪'; END IF;
END $$;

SELECT 'tada_event_checkin_reset_test: 全部通過' AS result;
ROLLBACK;
