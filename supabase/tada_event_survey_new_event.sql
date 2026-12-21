-- ============================================================================
-- 新增（或更新）一場出席調查活動。新活動時複製本檔，改內容後再執行。
-- 執行位置：Supabase SQL Editor → RUN（同一個 code 重跑＝更新內容）
--
-- code         網址用的代號（小寫英數與 -），連結是 https://tada-ai.org.tw/survey/?e=<code>
-- hsr_station  高鐵站名，例如 '台中'；填 NULL 表示這場不提供接送，頁面不顯示接送題
-- deadline     回覆截止時間（台北時間）；填 NULL 表示不設截止
-- is_open      TRUE 才收回覆；活動結束或要暫停時改 FALSE
-- ============================================================================

-- 第 6 屆第 2 次理監事聯席會議（115 年 12 月 24 日）
INSERT INTO tada_event_surveys
  (code, title, date_text, venue, hsr_station, intro, max_headcount, deadline, is_open)
VALUES
  ('board-6-2',
   '第6屆第2次理監事聯席會議',
   '115 年 12 月 24 日（四）15:30｜會後餐敘 17:30',
   '阿堂師料理（台中市南屯區筏子東街一段 83-5 號，附室內停車場）',
   '台中',
   E'主持人：陳理事長 肇浩\n出席者：本會理事、監事\n列席者：財團法人中衛發展中心 王世昌副總、候補理監事\n會後餐敘：下午 5:30（同會議場地）\n只參加會議或只參加餐敘，請在備註說明。',
   5,
   '2026-12-24 12:00'::timestamp AT TIME ZONE 'Asia/Taipei',
   TRUE)
ON CONFLICT (code) DO UPDATE SET
  title = EXCLUDED.title, date_text = EXCLUDED.date_text, venue = EXCLUDED.venue,
  hsr_station = EXCLUDED.hsr_station, intro = EXCLUDED.intro,
  max_headcount = EXCLUDED.max_headcount, deadline = EXCLUDED.deadline,
  is_open = EXCLUDED.is_open, updated_at = now();
