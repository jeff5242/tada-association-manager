-- ============================================================================
-- 補發收據申請（會員從 LINE「會務相關」→ /receipt-request/ 送出，後台「補發收據」分頁處理）
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
-- 依賴：tada_auth_roles.sql（tada_is_admin）
--
-- 權限：
--   匿名／已登入者：只能新增一筆「待處理」申請，不能讀、不能改（防止看到別人的資料）
--   admin：全權（讀、改狀態、刪）
-- ============================================================================

CREATE TABLE IF NOT EXISTS tada_receipt_requests (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        TEXT,                    -- LINE userId（從 LINE 開啟才有）
  display_name   TEXT,                    -- LINE 暱稱，僅供參考
  applicant_name TEXT NOT NULL CHECK (char_length(applicant_name) BETWEEN 1 AND 60),
  mobile         TEXT NOT NULL CHECK (mobile ~ '^09[0-9]{8}$'),
  email          TEXT CHECK (email IS NULL OR (char_length(email) <= 120 AND email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$')),
  fee_type       TEXT NOT NULL CHECK (fee_type IN ('join', 'annual', 'join_annual', 'donation', 'other')),
  paid_period    TEXT CHECK (char_length(paid_period) <= 40),     -- 繳費日期或年度，例：2026-08 或 115 年
  amount         INTEGER CHECK (amount IS NULL OR amount BETWEEN 1 AND 1000000),
  reason         TEXT NOT NULL CHECK (reason IN ('lost', 'title_fix', 'tax_id', 'e_copy', 'other')),
  receipt_title  TEXT CHECK (char_length(receipt_title) <= 80),   -- 收據抬頭（公司或個人名稱）
  tax_id         TEXT CHECK (tax_id IS NULL OR tax_id ~ '^[0-9]{8}$'),
  delivery       TEXT NOT NULL CHECK (delivery IN ('email', 'post')),
  address        TEXT CHECK (char_length(address) <= 160),
  note           TEXT CHECK (char_length(note) <= 500),
  status         TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'done', 'rejected')),
  admin_note     TEXT CHECK (char_length(admin_note) <= 500),
  handled_at     TIMESTAMPTZ,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- 寄送方式要有對應的聯絡資料
  CONSTRAINT receipt_req_delivery_target CHECK (
    (delivery = 'email' AND email IS NOT NULL) OR
    (delivery = 'post'  AND address IS NOT NULL AND char_length(address) >= 8)
  )
);

-- 通知秘書處的時間（Edge Function receipt-request-notify 寄出 Email／LINE 後寫入；NULL＝尚未通知）
ALTER TABLE tada_receipt_requests ADD COLUMN IF NOT EXISTS notified_at TIMESTAMPTZ;

CREATE INDEX IF NOT EXISTS tada_receipt_requests_status_idx ON tada_receipt_requests (status, created_at DESC);

ALTER TABLE tada_receipt_requests ENABLE ROW LEVEL SECURITY;

-- 公開表單：只能新增待處理的申請，不能預先填入處理結果
DROP POLICY IF EXISTS receipt_req_public_insert ON tada_receipt_requests;
CREATE POLICY receipt_req_public_insert ON tada_receipt_requests
  FOR INSERT TO anon, authenticated
  WITH CHECK (status = 'pending' AND admin_note IS NULL AND handled_at IS NULL AND notified_at IS NULL);

-- 管理者：全權
DROP POLICY IF EXISTS receipt_req_admin_all ON tada_receipt_requests;
CREATE POLICY receipt_req_admin_all ON tada_receipt_requests
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());

REVOKE ALL ON tada_receipt_requests FROM anon, authenticated;
GRANT INSERT ON tada_receipt_requests TO anon, authenticated;
GRANT SELECT, UPDATE, DELETE ON tada_receipt_requests TO authenticated;

NOTIFY pgrst, 'reload schema';
