-- ============================================================================
-- 新增（或更新）一場出席調查活動。新活動時複製本檔，改內容後再執行。
-- 執行位置：Supabase SQL Editor → RUN（同一個 code 重跑＝更新內容）
--
-- code         網址用的代號（小寫英數與 -），連結是 https://tada-ai.org.tw/survey/?e=<code>
-- hsr_station  高鐵站名，例如 '台中'；填 NULL 表示這場不提供接送，頁面不顯示接送題
-- deadline     回覆截止時間（台北時間）；填 NULL 表示不設截止
-- is_open      TRUE 才收回覆；活動結束或要暫停時改 FALSE
-- note_chips   備註的常用選項，填寫者點一下就加進備註；'{}'＝用頁面預設（素食、會晚到、會提早離開、自行開車）
-- 名單（tada_event_survey_roster）：有名單時，填寫者從名單選姓名並用手機後三碼驗證；
--   需要 tada_event_survey_roster.sql
-- ============================================================================

-- 第 6 屆第 2 次理監事聯席會議（115 年 12 月 24 日）
INSERT INTO tada_event_surveys
  (code, title, date_text, venue, hsr_station, intro, max_headcount, deadline, is_open, note_chips)
VALUES
  ('board-6-2',
   '第6屆第2次理監事聯席會議',
   '115 年 12 月 24 日（四）15:30｜會後餐敘 17:30',
   '阿堂師料理（台中市南屯區筏子東街一段 83-5 號，附室內停車場）',
   '台中',
   E'主持人：陳理事長 肇浩\n出席者：本會理事、監事\n列席者：財團法人中衛發展中心 王世昌副總、候補理監事\n會後餐敘：下午 5:30（同會議場地）\n只參加會議或只參加餐敘，請在備註點選。',
   5,
   '2026-12-24 12:00'::timestamp AT TIME ZONE 'Asia/Taipei',
   TRUE,
   '{只參加會議,只參加餐敘,素食,會晚到,會提早離開,自行開車}')
ON CONFLICT (code) DO UPDATE SET
  title = EXCLUDED.title, date_text = EXCLUDED.date_text, venue = EXCLUDED.venue,
  hsr_station = EXCLUDED.hsr_station, intro = EXCLUDED.intro,
  max_headcount = EXCLUDED.max_headcount, deadline = EXCLUDED.deadline,
  is_open = EXCLUDED.is_open, note_chips = EXCLUDED.note_chips, updated_at = now();

-- 名單：第六屆理監事（115/9/4 改選結果，見 /election-report/；理事長依本次開會通知）
-- 重跑時先清掉這場的名單再寫入，名單以本檔為準
DELETE FROM tada_event_survey_roster WHERE event_code = 'board-6-2';
INSERT INTO tada_event_survey_roster (event_code, name, role, sort) VALUES
  ('board-6-2', '陳肇浩', '理事長',   1),
  ('board-6-2', '林建智', '常務理事', 2),
  ('board-6-2', '唐迎華', '北區副理事長', 3),
  ('board-6-2', '許德全', '南區副理事長', 4),
  ('board-6-2', '朱家慶', '理事',     5),
  ('board-6-2', '胡馨元', '理事',     6),
  ('board-6-2', '李鎮嶺', '理事',     7),
  ('board-6-2', '蔡淑妍', '理事',     8),
  ('board-6-2', '蘇鵬',   '理事',     9),
  ('board-6-2', '陳耀松', '中區副理事長', 10),
  ('board-6-2', '王雅慧', '理事',    11),
  ('board-6-2', '歐陵合', '監事',    12),
  ('board-6-2', '劉中庸', '監事',    13),
  ('board-6-2', '許炳輝', '監事',    14),
  ('board-6-2', '李慶國', '候補理事', 15),
  ('board-6-2', '林岳毅', '候補理事', 16),
  ('board-6-2', '黃文賢', '候補理事', 17),
  ('board-6-2', '陳彥傑', '候補監事', 18),
  ('board-6-2', '陳雅琳', '秘書長',   19),
  ('board-6-2', '方乃正', '副秘書長', 20),
  -- 列席（2026-12-23 秘書長提供；正式理監事以外都算列席，含候補、秘書長、副秘書長）
  ('board-6-2', '王世昌', '列席',     21),
  ('board-6-2', '蘇揚',   '列席',     22),
  ('board-6-2', '陳冠臻', '列席',     23);
