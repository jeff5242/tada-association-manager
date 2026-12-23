-- ============================================================================
-- 出席調查：被別人列為隨行出席的名單人員，也算「名單已回覆」
-- 例：朱家慶回覆出席 2 位（朱家慶、王世昌副總），名單上的王世昌就算已回覆。
-- 比對方式：出席人員姓名去掉空白後，以名單姓名開頭，且不是回覆人自己。
-- 前置：tada_event_survey_roster.sql
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
-- ============================================================================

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
           'roster_replied', (
             SELECT count(*) FROM tada_event_survey_roster ro
              WHERE ro.event_code = s.code
                AND EXISTS (
                  SELECT 1 FROM tada_event_survey_responses x
                   WHERE x.event_code = s.code
                     AND (x.roster_name = ro.name
                          OR (x.attending AND coalesce(x.roster_name, '') <> ro.name
                              AND EXISTS (SELECT 1 FROM unnest(x.attendee_names) a
                                           WHERE starts_with(replace(a, ' ', ''), ro.name)))))))
  FROM tada_event_surveys s
  LEFT JOIN tada_event_survey_responses r ON r.event_code = s.code
  WHERE s.code = p_code
  GROUP BY s.code
$$;
REVOKE ALL ON FUNCTION event_survey_stats(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION event_survey_stats(TEXT) TO anon, authenticated;
