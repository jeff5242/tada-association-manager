#!/usr/bin/env node
// TADA 會員通知助理（tada-mcp）的端對端冒煙測試。
// 模擬「伺服器端串接」的用法（例如行程小秘）：
//   1. 動態註冊用戶端（DCR），redirect 指向本機 127.0.0.1
//   2. 開瀏覽器到 tada-ai.org.tw/mcp-login/ 讓會務人員登入、按「允許」
//   3. 用授權碼 + PKCE 換 access / refresh token
//   4. 用 access token 呼叫 MCP：initialize → tools/list → whoami → preview_audience
//   5. 寫入路徑只測「對象 0 人被拒」，不會真的建立草稿、通知管理者或發送
//   6. 用 refresh token 換新 token，再用新 token 呼叫 MCP
//
// 用法：node scripts/mcp-smoke.mjs [--port 8765]
// token 只放在記憶體，不寫檔、不印出全文。

import { createServer } from 'node:http';
import { createHash, randomBytes } from 'node:crypto';
import { spawn } from 'node:child_process';

const MCP_URL = 'https://ldjugtfxtxnpvkqvjxew.supabase.co/functions/v1/tada-mcp';
const AS_META_URL = 'https://tada-ai.org.tw/.well-known/oauth-authorization-server';
const PROTOCOL_VERSION = '2025-06-18';
const LOGIN_TIMEOUT_MS = 5 * 60 * 1000;

const args = process.argv.slice(2);
const portArg = args.indexOf('--port');
const port = portArg >= 0 ? Number(args[portArg + 1]) : 8765;
const redirectUri = `http://127.0.0.1:${port}/callback`;

const b64url = (buf) => Buffer.from(buf).toString('base64url');
const mask = (t) => (t ? `${t.slice(0, 6)}…（${t.length} 字元）` : '(無)');
let step = 0;
const ok = (msg) => console.log(`✅ ${++step}. ${msg}`);
const fail = (msg, detail) => {
  console.error(`❌ ${++step}. ${msg}`);
  if (detail !== undefined) console.error(typeof detail === 'string' ? detail : JSON.stringify(detail, null, 2));
  process.exit(1);
};

async function getJson(url, init) {
  const res = await fetch(url, init);
  const text = await res.text();
  let body;
  try { body = JSON.parse(text); } catch { body = text; }
  return { status: res.status, headers: res.headers, body };
}

async function checkMetadata() {
  const prm = await getJson(`${MCP_URL}/.well-known/oauth-protected-resource`);
  if (prm.status !== 200 || prm.body.resource !== MCP_URL) fail('資源設定檔不正確', prm.body);
  const as = await getJson(AS_META_URL);
  if (as.status !== 200 || !as.body.token_endpoint) fail('授權伺服器設定檔不正確', as.body);
  const challenge = await fetch(MCP_URL, { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{}' });
  if (challenge.status !== 401 || !challenge.headers.get('www-authenticate')) fail(`未授權呼叫應回 401，實際 ${challenge.status}`);
  ok('設定檔與 401 授權挑戰正常');
  return as.body;
}

async function register(meta) {
  const r = await getJson(meta.registration_endpoint, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      client_name: 'mcp-smoke（本機測試）',
      redirect_uris: [redirectUri],
      token_endpoint_auth_method: 'none',
      grant_types: ['authorization_code', 'refresh_token'],
      response_types: ['code'],
    }),
  });
  if (r.status !== 201 && r.status !== 200) fail('註冊用戶端失敗', r.body);
  ok(`註冊用戶端：${r.body.client_id}`);
  return r.body.client_id;
}

function waitForCode(expectedState) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { server.close(); reject(new Error('等待登入逾時（5 分鐘）')); }, LOGIN_TIMEOUT_MS);
    const server = createServer((req, res) => {
      const u = new URL(req.url, redirectUri);
      if (u.pathname !== '/callback') { res.writeHead(404).end(); return; }
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
      res.end('<h2>授權完成，可以關閉這個分頁，回到終端機看結果。</h2>');
      clearTimeout(timer);
      server.close();
      if (u.searchParams.get('state') !== expectedState) { reject(new Error('state 不符')); return; }
      if (u.searchParams.get('error')) { reject(new Error(`授權被拒：${u.searchParams.get('error')}`)); return; }
      resolve(u.searchParams.get('code'));
    });
    server.on('error', reject);
    server.listen(port, '127.0.0.1');
  });
}

async function authorize(meta, clientId) {
  const verifier = b64url(randomBytes(32));
  const challenge = b64url(createHash('sha256').update(verifier).digest());
  const state = b64url(randomBytes(12));
  const url = new URL(meta.authorization_endpoint);
  url.search = new URLSearchParams({
    response_type: 'code',
    client_id: clientId,
    redirect_uri: redirectUri,
    code_challenge: challenge,
    code_challenge_method: 'S256',
    state,
    scope: 'notice',
    resource: MCP_URL,
  }).toString();
  const codePromise = waitForCode(state);
  console.log(`\n👉 請在瀏覽器登入並按「允許」。瀏覽器沒有自動打開時，手動貼上這個網址：\n${url}\n`);
  spawn('open', [url.toString()], { stdio: 'ignore', detached: true }).on('error', () => {});
  const code = await codePromise.catch((e) => fail(e.message));
  ok('取得授權碼');
  return { code, verifier };
}

async function tokenRequest(meta, params) {
  return getJson(meta.token_endpoint, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(params).toString(),
  });
}

async function exchange(meta, clientId, { code, verifier }) {
  const r = await tokenRequest(meta, {
    grant_type: 'authorization_code', code, client_id: clientId, code_verifier: verifier, redirect_uri: redirectUri,
  });
  if (r.status !== 200 || !r.body.access_token) fail('授權碼換 token 失敗', r.body);
  ok(`換到 token：access ${mask(r.body.access_token)}，效期 ${r.body.expires_in} 秒；refresh ${mask(r.body.refresh_token)}`);
  const replay = await tokenRequest(meta, {
    grant_type: 'authorization_code', code, client_id: clientId, code_verifier: verifier, redirect_uri: redirectUri,
  });
  if (replay.status !== 400) fail(`同一個授權碼第二次使用應被拒，實際 ${replay.status}`, replay.body);
  ok('同一個授權碼無法重複使用');
  return r.body;
}

let rpcId = 0;
async function rpc(accessToken, method, params) {
  const r = await getJson(MCP_URL, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
      authorization: `Bearer ${accessToken}`,
      'mcp-protocol-version': PROTOCOL_VERSION,
    },
    body: JSON.stringify({ jsonrpc: '2.0', id: ++rpcId, method, params }),
  });
  if (r.status !== 200 || r.body.error) fail(`MCP ${method} 失敗（HTTP ${r.status}）`, r.body);
  return r.body.result;
}

async function callTool(accessToken, name, toolArgs = {}) {
  const result = await rpc(accessToken, 'tools/call', { name, arguments: toolArgs });
  const text = (result.content ?? []).map((c) => c.text).join('\n');
  if (result.isError) fail(`工具 ${name} 回傳錯誤`, text);
  return text;
}

async function exerciseMcp(accessToken) {
  const init = await rpc(accessToken, 'initialize', {
    protocolVersion: PROTOCOL_VERSION, capabilities: {}, clientInfo: { name: 'mcp-smoke', version: '1.0.0' },
  });
  ok(`initialize：${init.serverInfo?.name} ${init.serverInfo?.version}，協定 ${init.protocolVersion}`);
  const { tools } = await rpc(accessToken, 'tools/list', {});
  ok(`tools/list：${tools.map((t) => t.name).join('、')}`);
  console.log(`\n--- whoami ---\n${await callTool(accessToken, 'whoami')}\n`);
  ok('whoami');
  console.log(`--- preview_audience（預設對象：有效、待續約、榮譽、永久會員） ---\n${await callTool(accessToken, 'preview_audience', {})}\n`);
  ok('preview_audience');
  await refusesEmptyAudience(accessToken);
}

async function refusesEmptyAudience(accessToken) {
  const result = await rpc(accessToken, 'tools/call', {
    name: 'create_notice_draft',
    arguments: {
      title: '【測試】mcp-smoke，應被拒絕',
      channels: ['email'],
      email_body: '這份草稿的對象找不到任何會員，伺服器應拒絕建立。',
      audience: { member_nos: ['__no_such_member__'] },
    },
  });
  if (!result.isError) fail('對象為 0 人的草稿應被拒絕，實際卻建立了', result);
  ok('對象為 0 人時拒絕建立草稿（沒有通知管理者、沒有發送）');
}

async function rotate(meta, clientId, tokens) {
  const r = await tokenRequest(meta, { grant_type: 'refresh_token', refresh_token: tokens.refresh_token, client_id: clientId });
  if (r.status !== 200 || !r.body.access_token) fail('refresh token 換新失敗', r.body);
  ok('refresh token 換到新的 access token');
  await rpc(r.body.access_token, 'ping', {});
  ok('新的 access token 可以呼叫 MCP');
  return r.body;
}

const meta = await checkMetadata();
const clientId = await register(meta);
const grant = await authorize(meta, clientId);
const tokens = await exchange(meta, clientId, grant);
await exerciseMcp(tokens.access_token);
await rotate(meta, clientId, tokens);
console.log('\n全部通過。');
