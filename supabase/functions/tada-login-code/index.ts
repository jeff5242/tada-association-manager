// ── 後台登入驗證碼（TADA 自己寄信）──────────────────────────────
// 本 Supabase 專案與 HiMitsu 共用 Auth：內建 /auth/v1/otp 寄出的信是「HiMitsu 登入驗證碼」，
// 寄件者與範本都不能改（會影響 HiMitsu 使用者）。所以登入畫面改呼叫本函式：
//   1. 只處理 tada_staff 名單內、啟用中的 Email（名單外一律回 ok 但不寄，避免被拿來探測名單）
//   2. 同一個 Email 60 秒內只寄一次（tada_login_mail_claim）；冷卻中同樣回 ok、不寄
//   3. 用管理 API generate_link 產生 8 位數驗證碼（不寄信）；帳號不存在時先建立
//   4. 用 Resend 從 service@tada-ai.org.tw 寄出 TADA 版本的驗證信
// 前端拿到驗證碼後照舊打 /auth/v1/verify（type=email）換工作階段，權限仍由 tada_staff 決定。
//
// 需要的 Secrets：RESEND_API_KEY（已存在）。選填：MAIL_FROM
// 需要先跑：supabase/tada_login_mail.sql
//
// 部署：
//   supabase functions deploy tada-login-code --use-api --no-verify-jwt \
//     --project-ref ldjugtfxtxnpvkqvjxew

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const SB_URL = Deno.env.get('SUPABASE_URL')!;
const SRK = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const RESEND_KEY = Deno.env.get('RESEND_API_KEY');
const FROM = Deno.env.get('MAIL_FROM') ?? '台灣科技農企業發展協會 TADA <service@tada-ai.org.tw>';

const COOLDOWN_SECONDS = 60;
const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,190}\.[a-z]{2,}$/i;

const SR_HEADERS = { apikey: SRK, Authorization: `Bearer ${SRK}`, 'Content-Type': 'application/json' };

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

async function isActiveStaff(email: string): Promise<boolean> {
  const r = await fetch(
    `${SB_URL}/rest/v1/tada_staff?select=email&active=is.true&email=eq.${encodeURIComponent(email)}`,
    { headers: SR_HEADERS },
  );
  if (!r.ok) throw new Error(`staff lookup ${r.status}`);
  return (await r.json()).length > 0;
}

async function claimSendSlot(email: string): Promise<boolean> {
  const r = await fetch(`${SB_URL}/rest/v1/rpc/tada_login_mail_claim`, {
    method: 'POST',
    headers: SR_HEADERS,
    body: JSON.stringify({ p_email: email, p_cooldown: COOLDOWN_SECONDS }),
  });
  if (!r.ok) throw new Error(`claim ${r.status} ${await r.text()}`);
  return (await r.json()) === true;
}

async function generateOtp(email: string): Promise<string | null> {
  const r = await fetch(`${SB_URL}/auth/v1/admin/generate_link`, {
    method: 'POST',
    headers: SR_HEADERS,
    body: JSON.stringify({ type: 'magiclink', email }),
  });
  if (r.ok) return (await r.json()).email_otp ?? null;
  if (r.status === 404 || r.status === 422) return null;    // 帳號不存在
  throw new Error(`generate_link ${r.status} ${await r.text()}`);
}

async function createUser(email: string): Promise<void> {
  const r = await fetch(`${SB_URL}/auth/v1/admin/users`, {
    method: 'POST',
    headers: SR_HEADERS,
    body: JSON.stringify({ email, email_confirm: true }),
  });
  if (!r.ok && r.status !== 422) throw new Error(`create user ${r.status} ${await r.text()}`);
}

async function otpFor(email: string): Promise<string> {
  const first = await generateOtp(email);
  if (first) return first;
  await createUser(email);
  const second = await generateOtp(email);
  if (!second) throw new Error('generate_link returned no otp');
  return second;
}

function mailHtml(code: string): string {
  const spaced = code.split('').join(' ');
  return `<div style="font-family:'PingFang TC','Noto Sans TC',sans-serif;max-width:520px;margin:0 auto;padding:28px 24px;color:#1d2a22;">
  <div style="font-size:13px;color:#2f5d3a;letter-spacing:.08em;font-weight:600;">台灣科技農企業發展協會 TADA</div>
  <h1 style="font-size:20px;margin:6px 0 18px;">會務後台登入驗證碼</h1>
  <div style="font-size:32px;font-weight:700;letter-spacing:.18em;font-family:Menlo,monospace;background:#f3f6f1;border:1px solid #d5ddd6;padding:14px 18px;display:inline-block;">${spaced}</div>
  <p style="font-size:14px;line-height:1.8;margin:18px 0 6px;">請回到登入畫面，在「信裡的驗證碼」欄位輸入這 8 位數字，再按「用驗證碼登入」。驗證碼 1 小時內有效，只能用一次。</p>
  <p style="font-size:12px;line-height:1.8;color:#5b6b61;margin:0;">不是你本人要登入的話，請忽略這封信。請勿把驗證碼告訴任何人，協會人員不會向你索取驗證碼。</p>
  <hr style="border:none;border-top:1px solid #d5ddd6;margin:22px 0 10px;">
  <p style="font-size:11px;color:#5b6b61;margin:0;">TADA 會務後台　https://tada-ai.org.tw/tada-admin.html</p>
</div>`;
}

// Gmail threads mails with identical subjects and shows the oldest first, so an
// expired code ends up on top. A per-send timestamp keeps each mail separate.
function taipeiTime(): string {
  return new Intl.DateTimeFormat('zh-TW', {
    timeZone: 'Asia/Taipei', month: 'numeric', day: 'numeric',
    hour: '2-digit', minute: '2-digit', hour12: false,
  }).format(new Date());
}

async function sendMail(email: string, code: string): Promise<void> {
  if (!RESEND_KEY) throw new Error('RESEND_API_KEY missing');
  const r = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      from: FROM,
      to: [email],
      subject: `TADA 會務後台登入驗證碼（${taipeiTime()}）`,
      html: mailHtml(code),
      text: `TADA 會務後台登入驗證碼：${code}\n\n請回到登入畫面輸入這 8 位數字，1 小時內有效，只能用一次。\n不是你本人要登入的話，請忽略這封信。`,
    }),
  });
  if (!r.ok) throw new Error(`resend ${r.status} ${await r.text()}`);
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'method not allowed' }, 405);

  let email = '';
  try {
    email = String((await req.json()).email ?? '').trim().toLowerCase();
  } catch (_) {
    return json({ error: 'invalid body' }, 400);
  }
  if (!EMAIL_RE.test(email)) return json({ error: 'invalid email' }, 400);

  try {
    // 名單外不寄，但回應與名單內相同，外人無法用回應判斷誰是會務人員。
    if (!(await isActiveStaff(email))) return json({ ok: true });
    // 冷卻中也回 ok：若回 429，外人連按兩次就能從回應差異判斷這個 Email 在名單內。
    if (!(await claimSendSlot(email))) return json({ ok: true });
    await sendMail(email, await otpFor(email));
    return json({ ok: true });
  } catch (e) {
    console.error('tada-login-code failed', email, e instanceof Error ? e.message : e);
    return json({ error: 'send failed' }, 500);
  }
});
