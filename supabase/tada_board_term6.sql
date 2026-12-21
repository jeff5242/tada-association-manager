-- ============================================================================
-- 理監事名單（tada_board）換成第六屆
-- 來源：第六屆理監事改選結果 vote_outcome('66666666-6666-4666-8666-666666666666')
--       理事長依 115/12/24 第6屆第2次理監事聯席會議通知（主持人：陳理事長 肇浩）
-- 執行位置：Supabase SQL Editor → RUN（整段在一個交易內，失敗就全部不生效）
--
-- 職稱確認紀錄：
--   副理事長：唐迎華（北區，兼常務理事）、陳耀松（中區）、許德全（南區）（Jeff 2026-12-21 確認）。
--   常務監事劉中庸：Jeff 2026-12-21 確認（系統裡的常務監事選舉沒有結果）。
--   榮譽理事長：沿用第五屆吳昆民、宋鴻琳，加第五屆理事長胡炳輝（Jeff 2026-12-21 確認加胡炳輝）。
--   秘書長陳雅琳、副秘書長方乃正：Jeff 2026-12-21 確認。
-- 原本的第五屆名單（含 status 邀請狀態與 note 繳費備註）先備份到 tada_board_term5。
-- ============================================================================
BEGIN;

-- 備份第五屆（只在備份表不存在時建立，重跑不會覆蓋）
CREATE TABLE IF NOT EXISTS tada_board_term5 AS SELECT * FROM tada_board;
ALTER TABLE tada_board_term5 ENABLE ROW LEVEL SECURITY;   -- 不建 policy：只有 SQL Editor 讀得到

DELETE FROM tada_board;

INSERT INTO tada_board (role, name, company, note, status, sort) VALUES
  ('理事長',   '陳肇浩', '米屋智農股份有限公司',             NULL, 'pending',  0),
  ('榮譽理事長', '吳昆民', NULL,                             NULL, 'pending',  1),
  ('榮譽理事長', '宋鴻琳', NULL,                             NULL, 'pending',  2),
  ('榮譽理事長', '胡炳輝', NULL,                             NULL, 'pending',  3),
  ('常務理事', '林建智', '邰利冷凍',                         NULL, 'pending',  7),
  ('副理事長', '唐迎華', '翰碩電子股份有限公司',             '北區（兼常務理事）', 'pending',  4),
  ('副理事長', '許德全', '如記食品有限公司',                 '南區', 'pending',  6),
  ('理事',     '朱家慶', '財團法人中衛發展中心',             NULL, 'pending',  9),
  ('理事',     '胡馨元', '皆展有限公司',                     NULL, 'pending', 10),
  ('理事',     '李鎮嶺', '百二歲國際開發有限公司',           NULL, 'pending', 11),
  ('理事',     '蔡淑妍', '研華科技股份有限公司',             NULL, 'pending', 12),
  ('理事',     '蘇鵬',   '中央畜產有限公司',                 NULL, 'pending', 13),
  ('副理事長', '陳耀松', '青松農場',                         '中區', 'pending',  5),
  ('理事',     '王雅慧', '立瑞畜產有限公司',                 NULL, 'pending', 15),
  ('監事',     '歐陵合', '浤良食品股份有限公司',             NULL, 'pending', 17),
  ('常務監事', '劉中庸', '德大生技有限公司',                 NULL, 'pending', 16),
  ('監事',     '許炳輝', '振成繁養殖魚場',                   NULL, 'pending', 19),
  ('候補理事', '李慶國', '保證責任雲林縣新社果菜生產合作社', NULL, 'pending', 20),
  ('候補理事', '林岳毅', '台茂奈米生化股份有限公司',         NULL, 'pending', 21),
  ('候補理事', '黃文賢', NULL,                               NULL, 'pending', 22),
  ('候補監事', '陳彥傑', NULL,                               NULL, 'pending', 23),
  ('秘書長',   '陳雅琳', NULL,                               NULL, 'pending', 24),
  ('副秘書長', '方乃正', NULL,                               NULL, 'pending', 25);

-- 檢查：理事 11（含理事長、副理事長、常務理事）、監事 3（含常務監事）、候補理事 3、候補監事 1
DO $$
DECLARE d INT; s INT;
BEGIN
  SELECT count(*) INTO d FROM tada_board WHERE role IN ('理事長', '副理事長', '常務理事', '理事');
  SELECT count(*) INTO s FROM tada_board WHERE role IN ('常務監事', '監事');
  IF d <> 11 OR s <> 3 THEN
    RAISE EXCEPTION '人數不對：理事 % 位（應 11）、監事 % 位（應 3）。副理事長、常務監事請改原本那一列的職稱，不要另外新增一列。', d, s;
  END IF;
END $$;

COMMIT;
