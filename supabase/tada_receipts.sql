-- ============================================================================
-- 電子收據（第一期）：收據正本、取號計數器、事件軌跡、收據設定、開立／作廢／查驗 RPC
-- 規格：docs/電子收據開發規格.md
-- 執行位置：Supabase SQL Editor → RUN（可重複執行）
-- 依賴：tada_auth_roles.sql（tada_is_admin）
--
-- 權限總覽：
--   tada_receipts / tada_receipt_events：admin 可讀；寫入只走 SECURITY DEFINER RPC；anon 讀寫皆不可
--   tada_receipt_settings：admin 可讀寫（協會統編、具名、用印方式）；不放在 tada_config，
--     因為 tada_config 目前開放匿名寫入，收據具名不能被任意改
--   公開入口只有 receipt_by_token、receipt_by_code，只回該張收據需要的欄位
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ── 收據設定（admin 才能改）────────────────────────────────────────
CREATE TABLE IF NOT EXISTS tada_receipt_settings (
  key        TEXT PRIMARY KEY CHECK (key IN (
               'org_name', 'org_tax_id', 'org_cert_no', 'org_address',
               'receipt_chairman', 'receipt_treasurer', 'receipt_handler',
               'receipt_seal_mode', 'receipt_series_prefix')),
  value      TEXT NOT NULL DEFAULT '' CHECK (char_length(value) <= 200),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by TEXT
);
INSERT INTO tada_receipt_settings (key, value) VALUES
  ('org_name', '台灣科技農企業發展協會'),
  ('org_tax_id', '26389408'),
  ('org_cert_no', ''),
  ('org_address', ''),
  ('receipt_chairman', '陳肇浩'),
  ('receipt_treasurer', ''),
  ('receipt_handler', ''),
  ('receipt_seal_mode', 'system_note'),
  ('receipt_series_prefix', 'E')
ON CONFLICT (key) DO NOTHING;

-- ── 取號計數器（不用 SEQUENCE：交易回滾會跳號）──────────────────────
CREATE TABLE IF NOT EXISTS tada_receipt_counters (
  series   TEXT PRIMARY KEY,
  last_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_seq >= 0)
);

-- ── 收據正本 ──────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS tada_receipts (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  receipt_no      TEXT NOT NULL UNIQUE,
  series          TEXT NOT NULL,
  seq             INTEGER NOT NULL CHECK (seq > 0),
  issued_date     DATE NOT NULL,
  status          TEXT NOT NULL DEFAULT 'issued' CHECK (status IN ('issued', 'void')),
  member_id       UUID REFERENCES tada_members(id),
  member_no       TEXT,
  payer_name      TEXT NOT NULL CHECK (char_length(payer_name) BETWEEN 1 AND 80),
  payer_tax_id    TEXT CHECK (payer_tax_id IS NULL OR payer_tax_id ~ '^[0-9]{8}$'),
  amt_join        INTEGER NOT NULL DEFAULT 0 CHECK (amt_join >= 0),
  amt_annual      INTEGER NOT NULL DEFAULT 0 CHECK (amt_annual >= 0),
  amt_permanent   INTEGER NOT NULL DEFAULT 0 CHECK (amt_permanent >= 0),
  amt_donation    INTEGER NOT NULL DEFAULT 0 CHECK (amt_donation >= 0),
  amt_other       INTEGER NOT NULL DEFAULT 0 CHECK (amt_other >= 0),
  other_desc      TEXT CHECK (char_length(other_desc) <= 60),
  total           INTEGER NOT NULL,
  fee_period      TEXT CHECK (char_length(fee_period) <= 40),
  note            TEXT CHECK (char_length(note) <= 120),
  source_table    TEXT NOT NULL DEFAULT 'manual' CHECK (source_table IN ('tada_payments', 'tada_applications', 'tada_receipt_requests', 'manual')),
  source_id       UUID,
  verify_token    TEXT NOT NULL UNIQUE,
  verify_code     TEXT NOT NULL,
  org_snapshot    JSONB NOT NULL,
  signer_snapshot JSONB NOT NULL,
  replaces_id     UUID REFERENCES tada_receipts(id),
  void_reason     TEXT CHECK (char_length(void_reason) <= 200),
  voided_at       TIMESTAMPTZ,
  voided_by       TEXT,
  issued_by       TEXT NOT NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (series, seq),
  CONSTRAINT receipt_total_matches CHECK (
    total = amt_join + amt_annual + amt_permanent + amt_donation + amt_other AND total > 0)
);
-- 同一筆繳費只能有一張有效收據（連按兩次只成功一次）
CREATE UNIQUE INDEX IF NOT EXISTS tada_receipts_source_once
  ON tada_receipts (source_table, source_id) WHERE status = 'issued' AND source_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS tada_receipts_date_idx ON tada_receipts (issued_date DESC);

-- 內容不可改：只放行 issued → void 與作廢欄位；不能刪
CREATE OR REPLACE FUNCTION tada_receipts_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '收據不可刪除（%），請改用作廢', OLD.receipt_no;
  END IF;
  IF (to_jsonb(NEW) - ARRAY['status', 'void_reason', 'voided_at', 'voided_by'])
     IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'void_reason', 'voided_at', 'voided_by']) THEN
    RAISE EXCEPTION '收據內容不可修改（%）', OLD.receipt_no;
  END IF;
  IF OLD.status = 'void' AND NEW.status IS DISTINCT FROM 'void' THEN
    RAISE EXCEPTION '已作廢的收據不可恢復（%）', OLD.receipt_no;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS tada_receipts_guard ON tada_receipts;
CREATE TRIGGER tada_receipts_guard BEFORE UPDATE OR DELETE ON tada_receipts
  FOR EACH ROW EXECUTE FUNCTION tada_receipts_guard();

-- ── 事件軌跡（只增不改）─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS tada_receipt_events (
  id         BIGSERIAL PRIMARY KEY,
  receipt_id UUID NOT NULL REFERENCES tada_receipts(id),
  event      TEXT NOT NULL CHECK (event IN ('issued', 'emailed', 'line_pushed', 'viewed', 'verified', 'void', 'reissued')),
  actor      TEXT NOT NULL,
  detail     JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tada_receipt_events_receipt_idx ON tada_receipt_events (receipt_id, created_at DESC);

-- ── 手動查驗失敗次數（同一編號連錯 10 次鎖 1 小時）─────────────────
CREATE TABLE IF NOT EXISTS tada_receipt_code_fails (
  receipt_no   TEXT PRIMARY KEY,
  fails        INTEGER NOT NULL DEFAULT 0,
  locked_until TIMESTAMPTZ
);

-- ── RLS ─────────────────────────────────────────────────────────
ALTER TABLE tada_receipt_settings   ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_receipt_counters   ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_receipts           ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_receipt_events     ENABLE ROW LEVEL SECURITY;
ALTER TABLE tada_receipt_code_fails ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS receipt_settings_admin_all ON tada_receipt_settings;
CREATE POLICY receipt_settings_admin_all ON tada_receipt_settings
  FOR ALL TO authenticated USING (tada_is_admin()) WITH CHECK (tada_is_admin());
DROP POLICY IF EXISTS receipts_admin_read ON tada_receipts;
CREATE POLICY receipts_admin_read ON tada_receipts
  FOR SELECT TO authenticated USING (tada_is_admin());
DROP POLICY IF EXISTS receipt_events_admin_read ON tada_receipt_events;
CREATE POLICY receipt_events_admin_read ON tada_receipt_events
  FOR SELECT TO authenticated USING (tada_is_admin());
-- tada_receipt_counters、tada_receipt_code_fails：不建 policy，只有 RPC 能動

REVOKE ALL ON tada_receipt_settings, tada_receipt_counters, tada_receipts, tada_receipt_events, tada_receipt_code_fails FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON tada_receipt_settings TO authenticated;
GRANT SELECT ON tada_receipts, tada_receipt_events TO authenticated;

-- ── 工具函式 ─────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION tada_receipt_setting(p_key TEXT) RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT coalesce((SELECT value FROM tada_receipt_settings WHERE key = p_key), '')
$$;

-- 8 碼查驗碼：去掉容易看錯的 0 O 1 I L
CREATE OR REPLACE FUNCTION tada_receipt_new_code() RETURNS TEXT
LANGUAGE plpgsql VOLATILE SET search_path = public, extensions AS $$
DECLARE
  alphabet CONSTANT TEXT := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  b BYTEA := gen_random_bytes(8);
  v_out TEXT := '';
BEGIN
  FOR i IN 0..7 LOOP
    v_out := v_out || substr(alphabet, (get_byte(b, i) % length(alphabet)) + 1, 1);
  END LOOP;
  RETURN v_out;
END $$;

-- 公開頁需要的欄位（不含會員 id、來源、開立者）
CREATE OR REPLACE FUNCTION tada_receipt_public(r tada_receipts) RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'receipt_no', r.receipt_no, 'issued_date', r.issued_date, 'status', r.status,
    'payer_name', r.payer_name, 'payer_tax_id', r.payer_tax_id,
    'amt_join', r.amt_join, 'amt_annual', r.amt_annual, 'amt_permanent', r.amt_permanent,
    'amt_donation', r.amt_donation, 'amt_other', r.amt_other, 'other_desc', r.other_desc,
    'total', r.total, 'fee_period', r.fee_period, 'note', r.note,
    'verify_token', r.verify_token, 'verify_code', r.verify_code,
    'org', r.org_snapshot, 'signers', r.signer_snapshot,
    'voided_at', r.voided_at,
    'replaced_by', (SELECT jsonb_build_object('receipt_no', n.receipt_no, 'verify_token', n.verify_token)
                    FROM tada_receipts n WHERE n.replaces_id = r.id AND n.status = 'issued' LIMIT 1)
  )
$$;

-- ── 開立 ─────────────────────────────────────────────────────────
-- p: { payer_name, payer_tax_id?, member_id?, member_no?, issued_date?, amt_join?, amt_annual?,
--      amt_permanent?, amt_donation?, amt_other?, other_desc?, fee_period?, note?,
--      source_table?, source_id?, replaces_id? }
-- 回傳 { id, receipt_no, verify_token, verify_code, duplicate }
CREATE OR REPLACE FUNCTION receipt_issue(p JSONB) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_actor  TEXT := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_date   DATE := coalesce(nullif(p ->> 'issued_date', '')::date, (now() AT TIME ZONE 'Asia/Taipei')::date);
  v_series TEXT;
  v_seq    INTEGER;
  v_no     TEXT;
  v_src_t  TEXT := coalesce(nullif(p ->> 'source_table', ''), 'manual');
  v_src_id UUID := nullif(p ->> 'source_id', '')::uuid;
  v_row    tada_receipts;
  v_old    tada_receipts;
BEGIN
  IF NOT tada_is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;

  -- 同一來源已開過有效收據 → 直接回傳那一張
  IF v_src_id IS NOT NULL THEN
    SELECT * INTO v_old FROM tada_receipts WHERE source_table = v_src_t AND source_id = v_src_id AND status = 'issued';
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_old.id, 'receipt_no', v_old.receipt_no, 'verify_token', v_old.verify_token,
                                'verify_code', v_old.verify_code, 'duplicate', true);
    END IF;
  END IF;

  v_series := tada_receipt_setting('receipt_series_prefix') || (extract(year FROM v_date)::int - 1911)::text;

  BEGIN
    INSERT INTO tada_receipt_counters (series) VALUES (v_series) ON CONFLICT DO NOTHING;
    SELECT last_seq + 1 INTO v_seq FROM tada_receipt_counters WHERE series = v_series FOR UPDATE;
    UPDATE tada_receipt_counters SET last_seq = v_seq WHERE series = v_series;
    v_no := v_series || '-' || CASE WHEN v_seq < 10000 THEN lpad(v_seq::text, 4, '0') ELSE v_seq::text END;

    INSERT INTO tada_receipts (
      receipt_no, series, seq, issued_date, member_id, member_no, payer_name, payer_tax_id,
      amt_join, amt_annual, amt_permanent, amt_donation, amt_other, other_desc, total,
      fee_period, note, source_table, source_id, verify_token, verify_code,
      org_snapshot, signer_snapshot, replaces_id, issued_by)
    VALUES (
      v_no, v_series, v_seq, v_date,
      nullif(p ->> 'member_id', '')::uuid, nullif(trim(p ->> 'member_no'), ''),
      trim(p ->> 'payer_name'), nullif(trim(p ->> 'payer_tax_id'), ''),
      coalesce((p ->> 'amt_join')::int, 0), coalesce((p ->> 'amt_annual')::int, 0),
      coalesce((p ->> 'amt_permanent')::int, 0), coalesce((p ->> 'amt_donation')::int, 0),
      coalesce((p ->> 'amt_other')::int, 0), nullif(trim(p ->> 'other_desc'), ''),
      coalesce((p ->> 'amt_join')::int, 0) + coalesce((p ->> 'amt_annual')::int, 0)
        + coalesce((p ->> 'amt_permanent')::int, 0) + coalesce((p ->> 'amt_donation')::int, 0)
        + coalesce((p ->> 'amt_other')::int, 0),
      nullif(trim(p ->> 'fee_period'), ''), nullif(trim(p ->> 'note'), ''),
      v_src_t, v_src_id,
      rtrim(translate(encode(gen_random_bytes(16), 'base64'), '+/', '-_'), '='),
      tada_receipt_new_code(),
      jsonb_build_object('name', tada_receipt_setting('org_name'), 'tax_id', tada_receipt_setting('org_tax_id'),
                         'cert_no', tada_receipt_setting('org_cert_no'), 'address', tada_receipt_setting('org_address')),
      jsonb_build_object('chairman', tada_receipt_setting('receipt_chairman'), 'treasurer', tada_receipt_setting('receipt_treasurer'),
                         'handler', tada_receipt_setting('receipt_handler'), 'seal_mode', tada_receipt_setting('receipt_seal_mode')),
      nullif(p ->> 'replaces_id', '')::uuid, v_actor)
    RETURNING * INTO v_row;
  EXCEPTION WHEN unique_violation THEN
    -- 併發開立同一來源：本次取號一併回滾，回傳先完成的那一張
    SELECT * INTO v_old FROM tada_receipts WHERE source_table = v_src_t AND source_id = v_src_id AND status = 'issued';
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_old.id, 'receipt_no', v_old.receipt_no, 'verify_token', v_old.verify_token,
                                'verify_code', v_old.verify_code, 'duplicate', true);
    END IF;
    RAISE;
  END;

  INSERT INTO tada_receipt_events (receipt_id, event, actor, detail)
  VALUES (v_row.id, CASE WHEN v_row.replaces_id IS NULL THEN 'issued' ELSE 'reissued' END, v_actor,
          jsonb_build_object('total', v_row.total, 'source_table', v_src_t));

  RETURN jsonb_build_object('id', v_row.id, 'receipt_no', v_row.receipt_no, 'verify_token', v_row.verify_token,
                            'verify_code', v_row.verify_code, 'duplicate', false);
END $$;

-- ── 作廢 ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION receipt_void(p_id UUID, p_reason TEXT) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor TEXT := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_row   tada_receipts;
BEGIN
  IF NOT tada_is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF coalesce(trim(p_reason), '') = '' THEN RAISE EXCEPTION '作廢必須填寫原因'; END IF;
  UPDATE tada_receipts SET status = 'void', void_reason = left(trim(p_reason), 200), voided_at = now(), voided_by = v_actor
  WHERE id = p_id AND status = 'issued' RETURNING * INTO v_row;
  IF NOT FOUND THEN RAISE EXCEPTION '找不到有效的收據'; END IF;
  INSERT INTO tada_receipt_events (receipt_id, event, actor, detail)
  VALUES (v_row.id, 'void', v_actor, jsonb_build_object('reason', v_row.void_reason));
  RETURN jsonb_build_object('id', v_row.id, 'receipt_no', v_row.receipt_no, 'status', v_row.status);
END $$;

-- ── 公開查驗：權杖 ───────────────────────────────────────────────
CREATE OR REPLACE FUNCTION receipt_by_token(p_token TEXT) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE r tada_receipts;
BEGIN
  IF p_token IS NULL OR length(p_token) < 20 OR length(p_token) > 64 THEN RETURN NULL; END IF;
  SELECT * INTO r FROM tada_receipts WHERE verify_token = p_token;
  IF NOT FOUND THEN RETURN NULL; END IF;
  INSERT INTO tada_receipt_events (receipt_id, event, actor) VALUES (r.id, 'viewed', 'public');
  RETURN tada_receipt_public(r);
END $$;

-- ── 公開查驗：編號＋查驗碼（連錯 10 次鎖 1 小時）─────────────────────
CREATE OR REPLACE FUNCTION receipt_by_code(p_no TEXT, p_code TEXT) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_no   TEXT := upper(trim(coalesce(p_no, '')));
  v_code TEXT := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  f      tada_receipt_code_fails;
  r      tada_receipts;
BEGIN
  IF v_no = '' OR length(v_no) > 20 OR v_code = '' THEN RETURN NULL; END IF;
  SELECT * INTO f FROM tada_receipt_code_fails WHERE receipt_no = v_no;
  IF FOUND AND f.locked_until IS NOT NULL AND f.locked_until > now() THEN RETURN NULL; END IF;

  SELECT * INTO r FROM tada_receipts WHERE receipt_no = v_no;
  IF NOT FOUND OR r.verify_code <> v_code THEN
    INSERT INTO tada_receipt_code_fails AS cf (receipt_no, fails) VALUES (v_no, 1)
    ON CONFLICT (receipt_no) DO UPDATE SET
      fails = CASE WHEN cf.locked_until IS NOT NULL AND cf.locked_until <= now() THEN 1 ELSE cf.fails + 1 END,
      locked_until = CASE
        WHEN (CASE WHEN cf.locked_until IS NOT NULL AND cf.locked_until <= now() THEN 1 ELSE cf.fails + 1 END) >= 10
        THEN now() + interval '1 hour' ELSE NULL END;
    RETURN NULL;
  END IF;

  DELETE FROM tada_receipt_code_fails WHERE receipt_no = v_no;
  INSERT INTO tada_receipt_events (receipt_id, event, actor) VALUES (r.id, 'verified', 'public');
  RETURN tada_receipt_public(r);
END $$;

REVOKE ALL ON FUNCTION tada_receipt_setting(TEXT), tada_receipt_new_code(), tada_receipt_public(tada_receipts),
  receipt_issue(JSONB), receipt_void(UUID, TEXT), receipt_by_token(TEXT), receipt_by_code(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION receipt_issue(JSONB), receipt_void(UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION receipt_by_token(TEXT), receipt_by_code(TEXT, TEXT) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
