// node --experimental-strip-types --test supabase/functions/tada-mcp/util.test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  buildRedirect, chunk, describeAudience, isAllowedRedirect, noticeHtml, normalizeAudience,
  sha256b64url, validateDraft, verifyPkce,
} from './util.ts';

test('PKCE S256 matches the RFC 7636 appendix B example', async () => {
  const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
  const challenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';
  assert.equal(await sha256b64url(verifier), challenge);
  assert.equal(await verifyPkce(verifier, challenge), true);
  assert.equal(await verifyPkce(verifier + 'x', challenge), false);
});

test('PKCE rejects verifiers that are too short', async () => {
  assert.equal(await verifyPkce('short', await sha256b64url('short')), false);
});

test('redirect allowlist accepts Claude and localhost only', () => {
  assert.equal(isAllowedRedirect('https://claude.ai/api/mcp/auth_callback'), true);
  assert.equal(isAllowedRedirect('https://claude.com/api/mcp/auth_callback'), true);
  assert.equal(isAllowedRedirect('http://localhost:6274/oauth/callback'), true);
  assert.equal(isAllowedRedirect('http://127.0.0.1:33418/callback'), true);
  assert.equal(isAllowedRedirect('https://evil.example/cb'), false);
  assert.equal(isAllowedRedirect('https://claude.ai.evil.example/cb'), false);
  assert.equal(isAllowedRedirect('http://claude.ai/api/mcp/auth_callback'), false);
  assert.equal(isAllowedRedirect('https://claude.ai/cb#frag'), false);
  assert.equal(isAllowedRedirect('not a url'), false);
});

test('isAllowedRedirect allows only the exact 行程小秘 callback on xiaomi.milkidea.com', () => {
  assert.equal(isAllowedRedirect('https://xiaomi.milkidea.com/oauth/tada/callback'), true);
  assert.equal(isAllowedRedirect('https://xiaomi.milkidea.com/oauth/google/callback'), false);
  assert.equal(isAllowedRedirect('https://xiaomi.milkidea.com/oauth/tada/callback/x'), false);
  assert.equal(isAllowedRedirect('https://xiaomi.milkidea.com/oauth/tada/callback?next=x'), false);
  assert.equal(isAllowedRedirect('http://xiaomi.milkidea.com/oauth/tada/callback'), false);
  assert.equal(isAllowedRedirect('https://xiaomi.milkidea.com:8443/oauth/tada/callback'), false);
  assert.equal(isAllowedRedirect('https://evil.xiaomi.milkidea.com/oauth/tada/callback'), false);
});

test('buildRedirect keeps existing query and skips empty values', () => {
  const out = buildRedirect('http://localhost:1/cb?x=1', { code: 'abc', state: '' });
  assert.equal(out, 'http://localhost:1/cb?x=1&code=abc');
});

test('normalizeAudience rejects unknown fields and bad statuses', () => {
  assert.deepEqual(normalizeAudience(undefined), {});
  assert.deepEqual(normalizeAudience({ statuses: ['有效會員', '有效會員'] }), { statuses: ['有效會員'] });
  assert.throws(() => normalizeAudience({ industry: 'A' }), /不支援的欄位/);
  assert.throws(() => normalizeAudience({ statuses: ['退會會員'] }), /statuses 只能是/);
  assert.throws(() => normalizeAudience({ member_types: ['company'] }), /member_types 只能是/);
  assert.throws(() => normalizeAudience({ member_nos: 'A001' }), /必須是陣列/);
});

test('describeAudience summarises filters', () => {
  assert.equal(describeAudience({}), '有效、待續約、榮譽、永久會員');
  assert.equal(describeAudience({ statuses: ['有效會員'], member_types: ['group'], member_nos: ['1', '2'] }),
    '有效會員；團體會員；指定 2 位會員');
});

test('validateDraft requires content for every chosen channel', () => {
  const base = { title: '說明會通知', audience: {} };
  assert.throws(() => validateDraft({ ...base, channels: [] }), /至少要選一個/);
  assert.throws(() => validateDraft({ ...base, channels: ['sms'] }), /只能是 email、line/);
  assert.throws(() => validateDraft({ ...base, channels: ['email'], email_subject: 'S' }), /email_subject 與 email_body/);
  assert.throws(() => validateDraft({ ...base, channels: ['line'] }), /line_text/);
  assert.throws(() => validateDraft({ ...base, title: '  ', channels: ['line'], line_text: 'x' }), /title/);
  assert.throws(() => validateDraft({ ...base, channels: ['line'], line_text: 'x'.repeat(4901) }), /4900/);
});

test('validateDraft drops content of channels that were not chosen', () => {
  const d = validateDraft({
    title: ' 說明會 ', channels: ['line', 'line'], line_text: '明天見\r\n', email_subject: 'S', email_body: 'B',
  });
  assert.deepEqual(d, {
    title: '說明會', channels: ['line'], audience: {}, email_subject: null, email_body: null, line_text: '明天見',
  });
});

test('chunk splits arrays', () => {
  assert.deepEqual(chunk([1, 2, 3, 4, 5], 2), [[1, 2], [3, 4], [5]]);
  assert.deepEqual(chunk([], 3), []);
});

test('noticeHtml escapes markup and links URLs without swallowing CJK punctuation', () => {
  const html = noticeHtml('標題<b>', '請看 https://tada-ai.org.tw/a?x=1&y=2。謝謝\n\n<script>alert(1)</script>');
  assert.match(html, /標題&lt;b&gt;/);
  assert.match(html, /<a href="https:\/\/tada-ai.org.tw\/a\?x=1&amp;y=2" /);
  assert.match(html, /<\/a>。謝謝/);
  assert.doesNotMatch(html, /<script>/);
});
