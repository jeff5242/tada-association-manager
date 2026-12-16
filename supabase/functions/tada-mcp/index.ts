// TADA 會員通知助理：MCP 伺服器＋OAuth 授權伺服器＋後台核准發送。
//
// 同仁在 Claude Desktop／claude.ai「新增自訂連接器」貼上：
//   https://ldjugtfxtxnpvkqvjxew.supabase.co/functions/v1/tada-mcp
// 第一次使用會跳到 tada-ai.org.tw/mcp-login/，用後台同一套 Email 驗證碼登入並按「允許」。
//
// 路由（路徑都接在 /functions/v1/tada-mcp 後面）：
//   POST /                                     MCP（需 OAuth 存取權杖）
//   GET  /.well-known/oauth-protected-resource 受保護資源 metadata（RFC 9728）
//   GET  /.well-known/oauth-authorization-server  授權伺服器 metadata（同 tada-ai.org.tw 上那份）
//   POST /register                             動態用戶端註冊（RFC 7591）
//   GET  /client                               登入頁確認用戶端與回呼網址
//   POST /authorize/complete                   登入頁按「允許」（需後台登入權杖）
//   POST /token                                換發權杖
//   POST /notice/review                        後台核准／退回草稿（需 admin 登入權杖）
//
// 需要的 Secrets：RESEND_API_KEY、LINE_CHANNEL_ACCESS_TOKEN（其餘為 Supabase 預設）
// 部署：supabase functions deploy tada-mcp --use-api --no-verify-jwt --project-ref ldjugtfxtxnpvkqvjxew
// 資料表：supabase/tada_notice_mcp.sql

import { DbError, staffFromSupabaseJwt } from './db.ts';
import { handleMcp } from './mcp.ts';
import { reviewNotice } from './notices.ts';
import {
  authenticate, authServerMetadata, clientInfo, completeAuthorize, protectedResourceMetadata, register, token,
  unauthorized,
} from './oauth.ts';
import { CORS, json } from './util.ts';

async function route(req: Request): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname.replace(/^.*?\/tada-mcp/, '').replace(/\/+$/, '') || '/';
  const m = req.method;

  if (m === 'GET' && path.startsWith('/.well-known/oauth-protected-resource')) return json(protectedResourceMetadata());
  if (m === 'GET' && (path.startsWith('/.well-known/oauth-authorization-server') || path.startsWith('/.well-known/openid-configuration'))) {
    return json(authServerMetadata());
  }
  if (m === 'POST' && path === '/register') return register(req);
  if (m === 'GET' && path === '/client') return clientInfo(url);
  if (m === 'POST' && path === '/authorize/complete') return completeAuthorize(req);
  if (m === 'POST' && path === '/token') return token(req);

  if (m === 'POST' && path === '/notice/review') {
    const admin = await staffFromSupabaseJwt(req);
    if (!admin || admin.role !== 'admin') return json({ ok: false, error: '只有管理者可以核准或退回' }, 403);
    const body = await req.json().catch(() => ({})) as Record<string, string>;
    try {
      const notice = await reviewNotice(admin, String(body.id ?? ''), String(body.action ?? ''), String(body.note ?? ''), String(body.updated_at ?? ''));
      return json({ ok: true, notice });
    } catch (e) {
      if (e instanceof DbError) throw e;
      return json({ ok: false, error: e instanceof Error ? e.message : String(e) }, 409);
    }
  }

  if (path === '/') {
    if (m !== 'POST') return new Response(null, { status: 405, headers: { ...CORS, Allow: 'POST, OPTIONS' } });
    const who = await authenticate(req);
    if (who === 'missing' || who === 'invalid') return unauthorized(who === 'invalid');
    return handleMcp(req, who);
  }

  return json({ error: 'not_found' }, 404);
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    return await route(req);
  } catch (e) {
    console.error('tada-mcp error', e);
    return json({ error: 'server_error' }, 500);
  }
});
