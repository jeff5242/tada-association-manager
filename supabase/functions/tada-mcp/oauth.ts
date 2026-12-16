// OAuth 2.1 授權伺服器（MCP 授權規格）：動態註冊、授權碼＋PKCE、更新權杖輪替。
//
// 登入畫面放在 tada-ai.org.tw/mcp-login/（Supabase 預設網域不能送 HTML），
// 同仁在那裡用後台同一套 Email 驗證碼登入，按「允許」後呼叫本檔的 completeAuthorize。
// 授權伺服器的 metadata 同時放在 tada-ai.org.tw/.well-known/oauth-authorization-server。

import { activeStaff, enc, insert, nowIso, patchWhere, rest, SB_URL, Staff, staffFromSupabaseJwt } from './db.ts';
import { buildRedirect, isAllowedRedirect, json, oauthError, randomToken, sha256b64url, verifyPkce } from './util.ts';

export const ISSUER = 'https://tada-ai.org.tw';
export const LOGIN_PAGE = `${ISSUER}/mcp-login/`;
export const FN_BASE = Deno.env.get('MCP_PUBLIC_URL') ?? `${SB_URL}/functions/v1/tada-mcp`;
export const SCOPE = 'notice';

const CODE_TTL_S = 600;
const ACCESS_TTL_S = 3600;
const REFRESH_TTL_S = 30 * 24 * 3600;

export const PRM_URL = `${FN_BASE}/.well-known/oauth-protected-resource`;

export function protectedResourceMetadata() {
  return {
    resource: FN_BASE,
    authorization_servers: [ISSUER],
    scopes_supported: [SCOPE],
    bearer_methods_supported: ['header'],
    resource_name: 'TADA 會員通知助理',
  };
}

export function authServerMetadata() {
  return {
    issuer: ISSUER,
    authorization_endpoint: LOGIN_PAGE,
    token_endpoint: `${FN_BASE}/token`,
    registration_endpoint: `${FN_BASE}/register`,
    response_types_supported: ['code'],
    grant_types_supported: ['authorization_code', 'refresh_token'],
    code_challenge_methods_supported: ['S256'],
    token_endpoint_auth_methods_supported: ['none'],
    scopes_supported: [SCOPE],
  };
}

/** 401：告訴用戶端去哪裡找授權資訊（RFC 9728） */
export function unauthorized(invalidToken: boolean): Response {
  const parts = [`resource_metadata="${PRM_URL}"`, `scope="${SCOPE}"`];
  if (invalidToken) parts.unshift('error="invalid_token"');
  return json({ error: 'unauthorized' }, 401, { 'WWW-Authenticate': `Bearer ${parts.join(', ')}` });
}

const sameResource = (r: string | null | undefined) => !r || r.replace(/\/+$/, '') === FN_BASE;

interface ClientRow { client_id: string; client_name: string | null; redirect_uris: string[] }

async function findClient(clientId: string): Promise<ClientRow | null> {
  if (!clientId || clientId.length > 100) return null;
  const rows = await rest<ClientRow[]>(`tada_mcp_clients?client_id=eq.${enc(clientId)}&select=client_id,client_name,redirect_uris`);
  return rows[0] ?? null;
}

// ── 動態用戶端註冊（RFC 7591）────────────────────────────────────────────
export async function register(req: Request): Promise<Response> {
  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return oauthError('invalid_client_metadata', 'body 必須是 JSON'); }

  const uris = Array.isArray(body.redirect_uris) ? body.redirect_uris.map(String) : [];
  if (uris.length === 0 || uris.length > 5) return oauthError('invalid_redirect_uri', 'redirect_uris 需要 1～5 個');
  const bad = uris.filter((u) => !isAllowedRedirect(u));
  if (bad.length) return oauthError('invalid_redirect_uri', `不允許的回呼網址：${bad.join(', ')}`);

  const method = String(body.token_endpoint_auth_method ?? 'none');
  if (method !== 'none') return oauthError('invalid_client_metadata', '只支援公開用戶端（token_endpoint_auth_method=none）');

  const clientName = String(body.client_name ?? '').slice(0, 100) || null;
  const clientId = `tada_${randomToken(18)}`;
  await insert('tada_mcp_clients', { client_id: clientId, client_name: clientName, redirect_uris: uris });

  return json({
    client_id: clientId,
    client_id_issued_at: Math.floor(Date.now() / 1000),
    client_name: clientName,
    redirect_uris: uris,
    token_endpoint_auth_method: 'none',
    grant_types: ['authorization_code', 'refresh_token'],
    response_types: ['code'],
    scope: SCOPE,
  }, 201);
}

/**
 * 登入頁先呼叫這裡確認用戶端與回呼網址相符，才可以把錯誤導回用戶端；
 * 不相符時登入頁只能顯示錯誤（不可導到未驗證的網址）。
 */
export async function clientInfo(url: URL): Promise<Response> {
  const client = await findClient(url.searchParams.get('client_id') ?? '');
  const redirect = url.searchParams.get('redirect_uri') ?? '';
  if (!client) return json({ ok: false, error: '找不到這個應用程式的註冊資料，請回到 Claude 重新連接。' }, 400);
  if (!client.redirect_uris.includes(redirect)) return json({ ok: false, error: '回呼網址與註冊資料不符。' }, 400);
  return json({ ok: true, client_name: client.client_name ?? '未命名的應用程式' });
}

/** 登入頁按「允許」：驗證後台登入權杖，發一組授權碼 */
export async function completeAuthorize(req: Request): Promise<Response> {
  const staff = await staffFromSupabaseJwt(req);
  if (!staff) return json({ ok: false, error: '這個帳號沒有會務人員權限。' }, 403);

  let p: Record<string, string>;
  try { p = await req.json(); } catch { return json({ ok: false, error: 'bad json' }, 400); }

  const client = await findClient(p.client_id ?? '');
  if (!client || !client.redirect_uris.includes(p.redirect_uri ?? '')) {
    return json({ ok: false, error: '應用程式或回呼網址不符，請回到 Claude 重新連接。' }, 400);
  }
  const back = (params: Record<string, string | undefined>) =>
    json({ ok: true, redirect_to: buildRedirect(p.redirect_uri, { ...params, state: p.state }) });

  if (p.response_type !== 'code') return back({ error: 'unsupported_response_type' });
  if (p.code_challenge_method !== 'S256' || !/^[A-Za-z0-9_-]{43}$/.test(p.code_challenge ?? '')) {
    return back({ error: 'invalid_request', error_description: 'PKCE S256 is required' });
  }
  if (!sameResource(p.resource)) return back({ error: 'invalid_target', error_description: 'unknown resource' });
  if (p.deny === '1') return back({ error: 'access_denied' });

  const code = randomToken(32);
  await insert('tada_mcp_codes', {
    code_hash: await sha256b64url(code),
    client_id: client.client_id,
    email: staff.email,
    redirect_uri: p.redirect_uri,
    code_challenge: p.code_challenge,
    resource: p.resource || null,
    expires_at: new Date(Date.now() + CODE_TTL_S * 1000).toISOString(),
  });
  return back({ code, iss: ISSUER });
}

async function readForm(req: Request): Promise<Record<string, string>> {
  const type = req.headers.get('content-type') ?? '';
  if (type.includes('application/json')) return await req.json();
  return Object.fromEntries(new URLSearchParams(await req.text()));
}

async function issueTokens(clientId: string, email: string, family: string): Promise<Response> {
  const access = randomToken(32);
  const refresh = randomToken(32);
  const now = Date.now();
  await insert('tada_mcp_tokens', [
    { token_hash: await sha256b64url(access), kind: 'access', client_id: clientId, email, family,
      expires_at: new Date(now + ACCESS_TTL_S * 1000).toISOString() },
    { token_hash: await sha256b64url(refresh), kind: 'refresh', client_id: clientId, email, family,
      expires_at: new Date(now + REFRESH_TTL_S * 1000).toISOString() },
  ]);
  return json({ access_token: access, token_type: 'Bearer', expires_in: ACCESS_TTL_S, refresh_token: refresh, scope: SCOPE });
}

interface CodeRow { client_id: string; email: string; redirect_uri: string; code_challenge: string }
interface TokenRow { client_id: string; email: string; family: string }

// ── 權杖端點 ──────────────────────────────────────────────────────────────
export async function token(req: Request): Promise<Response> {
  let p: Record<string, string>;
  try { p = await readForm(req); } catch { return oauthError('invalid_request', '無法解析請求內容'); }

  if (p.grant_type === 'authorization_code') {
    if (!p.code || !p.code_verifier || !p.client_id) return oauthError('invalid_request', '缺少 code、code_verifier 或 client_id');
    // 先原子地標記已使用：同一組授權碼只能換一次
    const rows = await patchWhere<CodeRow>('tada_mcp_codes',
      `code_hash=eq.${enc(await sha256b64url(p.code))}&used_at=is.null&expires_at=gt.${enc(nowIso())}`,
      { used_at: nowIso() });
    const row = rows[0];
    if (!row || row.client_id !== p.client_id || row.redirect_uri !== p.redirect_uri) {
      return oauthError('invalid_grant', '授權碼無效、過期或已使用');
    }
    if (!(await verifyPkce(p.code_verifier, row.code_challenge))) return oauthError('invalid_grant', 'PKCE 驗證失敗');
    if (!sameResource(p.resource)) return oauthError('invalid_target', 'unknown resource');
    if (!(await activeStaff(row.email))) return oauthError('invalid_grant', '帳號已停用');
    return issueTokens(row.client_id, row.email, crypto.randomUUID());
  }

  if (p.grant_type === 'refresh_token') {
    if (!p.refresh_token) return oauthError('invalid_request', '缺少 refresh_token');
    const hash = await sha256b64url(p.refresh_token);
    const rows = await patchWhere<TokenRow>('tada_mcp_tokens',
      `token_hash=eq.${enc(hash)}&kind=eq.refresh&revoked_at=is.null&expires_at=gt.${enc(nowIso())}`,
      { revoked_at: nowIso() });
    const row = rows[0];
    if (!row) {
      // 已輪替掉的更新權杖又被拿來用 → 視為外流，整族撤銷
      const seen = await rest<TokenRow[]>(`tada_mcp_tokens?token_hash=eq.${enc(hash)}&select=family`);
      if (seen[0]) await patchWhere('tada_mcp_tokens', `family=eq.${seen[0].family}&revoked_at=is.null`, { revoked_at: nowIso() });
      return oauthError('invalid_grant', '更新權杖無效或已過期');
    }
    if (p.client_id && p.client_id !== row.client_id) return oauthError('invalid_grant', 'client_id 不符');
    if (!(await activeStaff(row.email))) return oauthError('invalid_grant', '帳號已停用');
    return issueTokens(row.client_id, row.email, row.family);
  }

  return oauthError('unsupported_grant_type', '只支援 authorization_code 與 refresh_token');
}

/** MCP 請求的身分：有效的存取權杖，而且人還在 tada_staff 名單內 */
export async function authenticate(req: Request): Promise<Staff | 'missing' | 'invalid'> {
  const m = /^Bearer\s+(\S+)$/i.exec(req.headers.get('authorization') ?? '');
  if (!m) return 'missing';
  const rows = await rest<{ email: string }[]>(
    `tada_mcp_tokens?token_hash=eq.${enc(await sha256b64url(m[1]))}&kind=eq.access&revoked_at=is.null`
    + `&expires_at=gt.${enc(nowIso())}&select=email`,
  );
  if (!rows[0]) return 'invalid';
  return (await activeStaff(rows[0].email)) ?? 'invalid';
}
