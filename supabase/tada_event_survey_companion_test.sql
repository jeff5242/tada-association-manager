-- ============================================================================
-- tada_event_survey_companion.sql 的測試：整段在交易內跑，最後 ROLLBACK，不留任何資料。
-- ============================================================================
BEGIN;
INSERT INTO tada_event_surveys (code, title, is_open, max_headcount) VALUES ('t-comp', '隨行測試', TRUE, 5);
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES
  ('t-comp', '測朱朱', '理事', 1), ('t-comp', '測王王', '列席', 2), ('t-comp', '測蘇蘇', '列席', 3), ('t-comp', '測李李', '理事', 4);
-- 測朱朱出席 2 位，帶「測王王副總」；測李李回覆不出席，但出席人員欄不可能有人
INSERT INTO tada_event_survey_responses (event_code, responder_id, contact_name, attending, headcount, attendee_names, roster_name, verified)
VALUES ('t-comp', 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '測朱朱', TRUE, 2, '{測朱朱,測王王副總}', '測朱朱', TRUE),
       ('t-comp', 'Ubbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', '測李李', FALSE, 0, '{}', '測李李', TRUE);
SET LOCAL ROLE anon;
DO $$ DECLARE s JSONB; BEGIN
  s := event_survey_stats('t-comp');
  -- 測朱朱、測李李（本人）＋測王王（隨行）＝3；測蘇蘇未回覆
  IF (s ->> 'roster_replied')::int <> 3 OR (s ->> 'roster_total')::int <> 4 OR (s ->> 'replies')::int <> 2 OR (s ->> 'headcount')::int <> 2
    THEN RAISE EXCEPTION 'FAIL 1: %', s; END IF;
END $$;
RESET ROLE;
SELECT 'tada_event_survey_companion_test: 全部通過' AS result;
ROLLBACK;
