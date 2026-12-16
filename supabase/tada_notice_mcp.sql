-- ============================================================================
-- 會員通知草稿＋MCP 連接器（OAuth）
--
-- 同仁在 Claude Desktop／claude.ai 加入「TADA 會員通知助理」連接器後，
-- 可以請 Claude 查收件人數、建立通知草稿；草稿一律要管理者在後台
-- 「📨 通知草稿」核准後，才由 edge function tada-mcp 用 Email／LINE 發出。
--
-- 所有寫入都走 tada-mcp（service role）；後台只讀草稿，核准／退回也呼叫 tada-mcp。
-- 在 Supabase SQL Editor 整段執行一次即可（可重複執行）。
-- ============================================================================

-- ── OAuth：動態註冊的用戶端（Claude Desktop、claude.ai、Claude Code）─────────
CREATE TABLE IF NOT EXISTS tada_mcp_clients (
  client_id     TEXT PRIMARY KEY,
  client_name   TEXT,
  redirect_uris TEXT[] NOT NULL CHECK (cardinality(redirect_uris) BETWEEN 1 AND 5),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ── OAuth：授權碼（10 分鐘、只能用一次；只存雜湊）──────────────────────────
CREATE TABLE IF NOT EXISTS tada_mcp_codes (
  code_hash      TEXT PRIMARY KEY,
  client_id      TEXT NOT NULL REFERENCES tada_mcp_clients (client_id) ON DELETE CASCADE,
  email          TEXT NOT NULL CHECK (email = lower(email)),
  redirect_uri   TEXT NOT NULL,
  code_challenge TEXT NOT NULL,
  resource       TEXT,
  expires_at     TIMESTAMPTZ NOT NULL,
  used_at        TIMESTAMPTZ,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ── OAuth：存取權杖與更新權杖（只存雜湊）─────────────────────────────────
-- family：同一次登入換出來的權杖同屬一族。已用過的更新權杖被重複使用時，
-- 整族撤銷（代表權杖外流）。
CREATE TABLE IF NOT EXISTS tada_mcp_tokens (
  token_hash TEXT PRIMARY KEY,
  kind       TEXT NOT NULL CHECK (kind IN ('access', 'refresh')),
  client_id  TEXT NOT NULL REFERENCES tada_mcp_clients (client_id) ON DELETE CASCADE,
  email      TEXT NOT NULL CHECK (email = lower(email)),
  family     UUID NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL,
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_mcp_tokens_family ON tada_mcp_tokens (family);

ALTER TABLE tada_mcp_clients ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_mcp_codes   ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_mcp_tokens  ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON tada_mcp_clients, tada_mcp_codes, tada_mcp_tokens FROM anon, authenticated;

-- ── 通知草稿 ─────────────────────────────────────────────────────────────
-- status：pending 待核准 → sending 發送中 → sent／partial（部分失敗）／failed
--         pending → rejected（管理者退回）／cancelled（建立者取消）
CREATE TABLE IF NOT EXISTS tada_notices (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title         TEXT NOT NULL CHECK (char_length(title) BETWEEN 1 AND 100),
  channels      TEXT[] NOT NULL CHECK (cardinality(channels) > 0 AND channels <@ ARRAY['email', 'line']),
  audience      JSONB NOT NULL DEFAULT '{}'::jsonb,
  email_subject TEXT CHECK (char_length(email_subject) <= 150),
  email_body    TEXT CHECK (char_length(email_body) <= 20000),
  line_text     TEXT CHECK (char_length(line_text) <= 4900),
  status        TEXT NOT NULL DEFAULT 'pending'
                CHECK (status IN ('pending', 'sending', 'sent', 'partial', 'failed', 'rejected', 'cancelled')),
  created_by    TEXT NOT NULL CHECK (created_by = lower(created_by)),
  created_via   TEXT NOT NULL DEFAULT 'mcp',
  review_note   TEXT CHECK (char_length(review_note) <= 500),
  reviewed_by   TEXT,
  reviewed_at   TIMESTAMPTZ,
  sent_at       TIMESTAMPTZ,
  result        JSONB,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT notice_email_content CHECK (NOT ('email' = ANY (channels)) OR (email_subject <> '' AND email_body <> '')),
  CONSTRAINT notice_line_content  CHECK (NOT ('line' = ANY (channels)) OR line_text <> '')
);
CREATE INDEX IF NOT EXISTS idx_notices_status ON tada_notices (status, created_at DESC);

ALTER TABLE tada_notices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON tada_notices FROM anon, authenticated;
GRANT SELECT ON tada_notices TO authenticated;
DROP POLICY IF EXISTS notices_staff_read ON tada_notices;
CREATE POLICY notices_staff_read ON tada_notices FOR SELECT TO authenticated USING (tada_is_staff());

-- ── 收件名單：MCP 預覽、後台核准、實際發送都用這一個函式，結果一致 ─────────
-- p_audience：
--   statuses           會員狀態（預設：有效、待續約、榮譽、永久；退會一律排除）
--   member_types       personal／group（不給＝全部）
--   member_nos         只發給這些會員編號（不給＝不限）
--   exclude_member_nos 排除這些會員編號
CREATE OR REPLACE FUNCTION tada_notice_recipients(p_audience JSONB)
RETURNS TABLE (
  member_id    UUID,
  member_no    TEXT,
  name         TEXT,
  company      TEXT,
  status       TEXT,
  member_type  TEXT,
  email        TEXT,
  line_user_id TEXT
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_allowed  TEXT[] := ARRAY['有效會員', '待續約會員', '待審核', '榮譽會員', '永久會員'];
  v_statuses TEXT[];
  v_types    TEXT[];
  v_nos      TEXT[];
  v_exclude  TEXT[];
  v_aud      JSONB := coalesce(p_audience, '{}'::jsonb);
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' AND NOT tada_is_staff() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  v_statuses := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_aud -> 'statuses') = 'array' THEN v_aud -> 'statuses' ELSE '[]'::jsonb END));
  IF cardinality(v_statuses) = 0 THEN
    v_statuses := ARRAY['有效會員', '待續約會員', '榮譽會員', '永久會員'];
  ELSIF NOT (v_statuses <@ v_allowed) THEN
    RAISE EXCEPTION '會員狀態只能是：%', array_to_string(v_allowed, '、') USING ERRCODE = '22023';
  END IF;

  v_types   := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_aud -> 'member_types') = 'array' THEN v_aud -> 'member_types' ELSE '[]'::jsonb END));
  v_nos     := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_aud -> 'member_nos') = 'array' THEN v_aud -> 'member_nos' ELSE '[]'::jsonb END));
  v_exclude := ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_aud -> 'exclude_member_nos') = 'array' THEN v_aud -> 'exclude_member_nos' ELSE '[]'::jsonb END));

  RETURN QUERY
  SELECT m.id, m.member_no, m.name, m.company, m.status, m.member_type,
         lower(nullif(trim(coalesce(nullif(trim(m.email), ''), m.contact_email)), '')),
         nullif(trim(m.line_user_id), '')
  FROM tada_members m
  WHERE NOT coalesce(m.hidden, FALSE)
    AND coalesce(m.status, '') NOT LIKE '%退會%'
    AND m.status = ANY (v_statuses)
    AND (cardinality(v_types) = 0 OR m.member_type = ANY (v_types))
    AND (cardinality(v_nos) = 0 OR m.member_no = ANY (v_nos))
    AND NOT (coalesce(m.member_no, '') = ANY (v_exclude))
  ORDER BY m.member_no;
END $$;

REVOKE ALL ON FUNCTION tada_notice_recipients(JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION tada_notice_recipients(JSONB) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
