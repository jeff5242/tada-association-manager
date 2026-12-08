-- ============================================================================
-- 後台登入驗證信改由 TADA 自己寄（edge function tada-login-code）
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
--
-- 背景：本 Supabase 專案與 HiMitsu 共用 Auth，內建登入信的寄件者與範本都是 HiMitsu 的，
-- 不能改。所以 tada-login-code 用管理 API 產生驗證碼（不寄信），再用 Resend 從
-- service@tada-ai.org.tw 寄出 TADA 版本的信。
--
-- 本檔只建一張「寄信冷卻」表：同一個 Email 60 秒內只寄一次，避免被拿來灌信。
-- 只有 service role（edge function）能用，前端讀寫不到。
-- ============================================================================

CREATE TABLE IF NOT EXISTS tada_login_mail_log (
  email        TEXT PRIMARY KEY CHECK (email = lower(email)),
  last_sent_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  sent_count   INTEGER NOT NULL DEFAULT 1
);
ALTER TABLE tada_login_mail_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON tada_login_mail_log FROM anon, authenticated;

-- 搶寄信額度：距離上次寄信超過 p_cooldown 秒才回傳 TRUE（並記下這次）。
-- 用單一 upsert 判斷，兩個請求同時進來只會有一個拿到 TRUE。
CREATE OR REPLACE FUNCTION tada_login_mail_claim(p_email TEXT, p_cooldown INTEGER DEFAULT 60)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_hit TEXT;
BEGIN
  INSERT INTO tada_login_mail_log AS l (email) VALUES (lower(p_email))
  ON CONFLICT (email) DO UPDATE
    SET last_sent_at = now(), sent_count = l.sent_count + 1
    WHERE l.last_sent_at < now() - make_interval(secs => p_cooldown)
  RETURNING email INTO v_hit;
  RETURN v_hit IS NOT NULL;
END $$;

REVOKE ALL ON FUNCTION tada_login_mail_claim(TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION tada_login_mail_claim(TEXT, INTEGER) TO service_role;

NOTIFY pgrst, 'reload schema';
