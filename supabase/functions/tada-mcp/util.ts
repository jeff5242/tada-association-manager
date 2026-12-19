// 純函式：不碰網路與環境變數，Deno（edge function）與 Node（單元測試）都能載入。

export const CORS: Record<string, string> = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, content-type, mcp-protocol-version, mcp-session-id, apikey, x-client-info',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Expose-Headers': 'WWW-Authenticate, Mcp-Session-Id',
};

export function json(body: unknown, status = 200, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...extra },
  });
}

/** OAuth 錯誤回應（RFC 6749 §5.2 格式） */
export function oauthError(error: string, description: string, status = 400): Response {
  return json({ error, error_description: description }, status);
}

function base64url(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/** 不可預測的隨機字串（權杖、授權碼、client_id 用） */
export function randomToken(bytes = 32): string {
  return base64url(crypto.getRandomValues(new Uint8Array(bytes)));
}

/** 資料庫只存雜湊，外流的資料表無法直接拿來用 */
export async function sha256b64url(input: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(input));
  return base64url(new Uint8Array(digest));
}

/** PKCE S256：BASE64URL(SHA256(verifier)) 必須等於當初的 code_challenge */
export async function verifyPkce(verifier: string, challenge: string): Promise<boolean> {
  if (!/^[A-Za-z0-9._~-]{43,128}$/.test(verifier)) return false;
  return (await sha256b64url(verifier)) === challenge;
}

/** 伺服器端串接的回呼網址：整串完全相符才放行（不收額外的查詢參數、子網域或連接埠） */
const EXACT_REDIRECTS: readonly string[] = [
  'https://xiaomi.milkidea.com/oauth/tada/callback', // 行程小秘（LINE 行程秘書）
];

/**
 * 只允許 Claude 的回呼網址、本機（Claude Code、MCP Inspector、scripts/mcp-smoke.mjs）
 * 與 EXACT_REDIRECTS。擋掉任意網址，避免有人註冊假用戶端把授權碼導到自己的網站。
 */
export function isAllowedRedirect(uri: string): boolean {
  let u: URL;
  try { u = new URL(uri); } catch { return false; }
  if (u.hash) return false;
  if (EXACT_REDIRECTS.includes(uri)) return true;
  if (u.protocol === 'https:' && (u.hostname === 'claude.ai' || u.hostname === 'claude.com')) return true;
  if (u.protocol === 'http:' && (u.hostname === 'localhost' || u.hostname === '127.0.0.1')) return true;
  return false;
}

/** 依授權結果組出要導回用戶端的網址（保留原本的查詢參數） */
export function buildRedirect(redirectUri: string, params: Record<string, string | undefined>): string {
  const u = new URL(redirectUri);
  for (const [k, v] of Object.entries(params)) if (v !== undefined && v !== '') u.searchParams.set(k, v);
  return u.toString();
}

export const MEMBER_STATUSES = ['有效會員', '待續約會員', '待審核', '榮譽會員', '永久會員'] as const;
export const MEMBER_TYPES = ['personal', 'group'] as const;

export interface Audience {
  statuses?: string[];
  member_types?: string[];
  member_nos?: string[];
  exclude_member_nos?: string[];
}

const MAX_MEMBER_NOS = 500;

function stringList(v: unknown, field: string, allowed?: readonly string[]): string[] | undefined {
  if (v === undefined || v === null) return undefined;
  if (!Array.isArray(v)) throw new Error(`${field} 必須是陣列`);
  if (v.length > MAX_MEMBER_NOS) throw new Error(`${field} 最多 ${MAX_MEMBER_NOS} 筆`);
  const out = v.map((x) => String(x ?? '').trim()).filter(Boolean);
  if (allowed) {
    const bad = out.filter((x) => !allowed.includes(x));
    if (bad.length) throw new Error(`${field} 只能是：${allowed.join('、')}（收到：${bad.join('、')}）`);
  }
  return out.length ? [...new Set(out)] : undefined;
}

/** 把模型傳來的對象條件整理成固定格式；不認得的欄位直接拒絕，避免以為有篩選其實沒有 */
export function normalizeAudience(raw: unknown): Audience {
  if (raw === undefined || raw === null) return {};
  if (typeof raw !== 'object' || Array.isArray(raw)) throw new Error('audience 必須是物件');
  const obj = raw as Record<string, unknown>;
  const known = ['statuses', 'member_types', 'member_nos', 'exclude_member_nos'];
  const unknown = Object.keys(obj).filter((k) => !known.includes(k));
  if (unknown.length) throw new Error(`audience 不支援的欄位：${unknown.join('、')}`);
  const out: Audience = {};
  const statuses = stringList(obj.statuses, 'statuses', MEMBER_STATUSES);
  const types = stringList(obj.member_types, 'member_types', MEMBER_TYPES);
  const nos = stringList(obj.member_nos, 'member_nos');
  const exclude = stringList(obj.exclude_member_nos, 'exclude_member_nos');
  if (statuses) out.statuses = statuses;
  if (types) out.member_types = types;
  if (nos) out.member_nos = nos;
  if (exclude) out.exclude_member_nos = exclude;
  return out;
}

/** 給人看的對象描述，草稿清單與管理者通知用 */
export function describeAudience(a: Audience): string {
  const parts: string[] = [];
  parts.push(a.statuses?.length ? a.statuses.join('、') : '有效、待續約、榮譽、永久會員');
  if (a.member_types?.length) parts.push(a.member_types.map((t) => (t === 'group' ? '團體會員' : '個人會員')).join('、'));
  if (a.member_nos?.length) parts.push(`指定 ${a.member_nos.length} 位會員`);
  if (a.exclude_member_nos?.length) parts.push(`排除 ${a.exclude_member_nos.length} 位`);
  return parts.join('；');
}

export const LIMITS = { title: 100, emailSubject: 150, emailBody: 20000, lineText: 4900 } as const;
export type Channel = 'email' | 'line';

export interface DraftInput {
  title: string;
  channels: Channel[];
  audience: Audience;
  email_subject: string | null;
  email_body: string | null;
  line_text: string | null;
}

function text(v: unknown): string {
  return typeof v === 'string' ? v.replace(/\r\n/g, '\n').trim() : '';
}

/** 檢查建立／修改草稿的內容；選了哪個管道，就必須有那個管道的內容 */
export function validateDraft(raw: Record<string, unknown>): DraftInput {
  const title = text(raw.title);
  if (!title) throw new Error('title（草稿標題）不能空白');
  if (title.length > LIMITS.title) throw new Error(`title 最多 ${LIMITS.title} 字`);

  if (!Array.isArray(raw.channels) || raw.channels.length === 0) throw new Error('channels 至少要選一個：email、line');
  const channels = [...new Set(raw.channels.map((c) => String(c)))] as Channel[];
  const badCh = channels.filter((c) => c !== 'email' && c !== 'line');
  if (badCh.length) throw new Error(`channels 只能是 email、line（收到：${badCh.join('、')}）`);

  const subject = text(raw.email_subject);
  const body = text(raw.email_body);
  const line = text(raw.line_text);
  if (channels.includes('email')) {
    if (!subject || !body) throw new Error('選了 email，就必須提供 email_subject 與 email_body');
    if (subject.length > LIMITS.emailSubject) throw new Error(`email_subject 最多 ${LIMITS.emailSubject} 字`);
    if (body.length > LIMITS.emailBody) throw new Error(`email_body 最多 ${LIMITS.emailBody} 字`);
  }
  if (channels.includes('line')) {
    if (!line) throw new Error('選了 line，就必須提供 line_text');
    if (line.length > LIMITS.lineText) throw new Error(`line_text 最多 ${LIMITS.lineText} 字`);
  }

  return {
    title,
    channels,
    audience: normalizeAudience(raw.audience),
    email_subject: channels.includes('email') ? subject : null,
    email_body: channels.includes('email') ? body : null,
    line_text: channels.includes('line') ? line : null,
  };
}

const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
export const isEmail = (s: string | null | undefined): s is string => !!s && EMAIL_RE.test(s);

export function chunk<T>(arr: T[], size: number): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < arr.length; i += size) out.push(arr.slice(i, i + size));
  return out;
}

export function escapeHtml(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));
}

/** 純文字內文轉成信件 HTML：跳脫、換行、網址變連結 */
export function noticeHtml(subject: string, body: string): string {
  const paragraphs = escapeHtml(body)
    .replace(/https?:\/\/[^\s<\u3000-\u303f\uff00-\uffef]+/g, (u) => `<a href="${u}" style="color:#2d5235;">${u}</a>`)
    .split(/\n{2,}/)
    .map((p) => `<p style="margin:0 0 14px;line-height:1.8;">${p.replace(/\n/g, '<br>')}</p>`)
    .join('');
  return `<div style="font-family:'Noto Sans TC',system-ui,sans-serif;max-width:600px;margin:0 auto;padding:24px;color:#1d2a1f;font-size:15px;">
<p style="margin:0 0 4px;color:#2d5235;font-size:13px;letter-spacing:.06em;font-weight:700;">台灣科技農企業發展協會 TADA</p>
<h1 style="margin:0 0 20px;font-size:20px;color:#1a3320;">${escapeHtml(subject)}</h1>
${paragraphs}
<hr style="border:none;border-top:1px solid #d9dfd5;margin:24px 0 12px;">
<p style="margin:0;font-size:12px;color:#6b7a6e;line-height:1.7;">這封信由台灣科技農企業發展協會寄給會員。有問題請直接回覆這封信。<br><a href="https://tada-ai.org.tw" style="color:#6b7a6e;">tada-ai.org.tw</a></p>
</div>`;
}
