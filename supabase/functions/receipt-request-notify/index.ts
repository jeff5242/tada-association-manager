// ── 補發收據申請 → 通知秘書處 ─────────────────────────────────
// 會員在 /payment/receipt/ 送出申請後，前端呼叫本函式（不帶任何資料）。
// 函式用 service role 讀出「尚未通知」的申請，逐筆：
//   1. Email 寄到秘書處群組 service@tada-ai.org.tw（收件人固定，不能被拿來寄給別人）
//   2. LINE push 給 tada_line_users.is_admin = true 的會務人員（另可用 Secret
//      RECEIPT_NOTIFY_LINE_TO 加上群組 ID，逗號分隔）
//   3. 寫入 notified_at，同一筆只通知一次
//
// 需要的 Secrets：RESEND_API_KEY、LINE_CHANNEL_ACCESS_TOKEN（已存在）
//   選填：RECEIPT_NOTIFY_EMAIL（預設 service@tada-ai.org.tw）、RECEIPT_NOTIFY_LINE_TO
//
// 部署：
//   supabase functions deploy receipt-request-notify --use-api --no-verify-jwt \
//     --project-ref ldjugtfxtxnpvkqvjxew
//
// 防濫用：不接受任何參數；每次最多處理 MAX_PER_CALL 筆、只看 LOOKBACK_HOURS 內的申請。
// 重複呼叫不會重複通知（notified_at 已寫入的不再處理）。

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const SB_URL = Deno.env.get('SUPABASE_URL')!;
const SRK = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const RESEND_KEY = Deno.env.get('RESEND_API_KEY');
const LINE_TOKEN = Deno.env.get('LINE_CHANNEL_ACCESS_TOKEN');
const FROM = Deno.env.get('MAIL_FROM') ?? '台灣科技農企業發展協會 TADA <service@tada-ai.org.tw>';
const NOTIFY_EMAIL = Deno.env.get('RECEIPT_NOTIFY_EMAIL') ?? 'service@tada-ai.org.tw';
const EXTRA_LINE_TO = (Deno.env.get('RECEIPT_NOTIFY_LINE_TO') ?? '').split(',').map((s) => s.trim()).filter(Boolean);
const ADMIN_URL = 'https://tada-ai.org.tw/tada-admin.html';

const MAX_PER_CALL = 5;
const LOOKBACK_HOURS = 24;

const FEE: Record<string, string> = { annual: '常年會費', join_annual: '入會費＋常年會費', join: '入會費', donation: '捐款', other: '其他' };
const REASON: Record<string, string> = { lost: '收據遺失', title_fix: '抬頭更正', tax_id: '加註統一編號', e_copy: '需要電子檔', other: '其他' };

interface ReceiptRequest {
  id: string;
  applicant_name: string;
  mobile: string;
  email: string | null;
  fee_type: string;
  paid_period: string | null;
  amount: number | null;
  reason: string;
  receipt_title: string | null;
  tax_id: string | null;
  delivery: string;
  address: string | null;
  note: string | null;
  created_at: string;
}

const SB_HEADERS = { apikey: SRK, Authorization: `Bearer ${SRK}`, 'Content-Type': 'application/json' };

function json(o: unknown, status = 200): Response {
  return new Response(JSON.stringify(o), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

function esc(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));
}

function summaryLines(r: ReceiptRequest): string[] {
  const when = new Date(r.created_at).toLocaleString('zh-TW', { timeZone: 'Asia/Taipei', hour12: false });
  return [
    `申請人：${r.applicant_name}`,
    `手機：${r.mobile}`,
    `項目：${FEE[r.fee_type] ?? r.fee_type}${r.amount ? ` NT$${r.amount.toLocaleString('en-US')}` : ''}${r.paid_period ? `（${r.paid_period}）` : ''}`,
    `原因：${REASON[r.reason] ?? r.reason}`,
    ...(r.receipt_title ? [`抬頭：${r.receipt_title}`] : []),
    ...(r.tax_id ? [`統編：${r.tax_id}`] : []),
    `寄送：${r.delivery === 'email' ? `Email ${r.email ?? ''}` : `郵寄 ${r.address ?? ''}`}`,
    ...(r.note ? [`備註：${r.note}`] : []),
    `申請時間：${when}`,
  ];
}

async function sendEmail(r: ReceiptRequest): Promise<boolean> {
  if (!RESEND_KEY) return false;
  const lines = summaryLines(r);
  const html = `<p>收到一筆補發收據申請，請到後台「會員 → 🧾 補發收據」處理。</p>`
    + `<table style="border-collapse:collapse;font-size:14px;line-height:1.8">`
    + lines.map((l) => { const i = l.indexOf('：'); return `<tr><td style="color:#666;padding-right:12px">${esc(l.slice(0, i))}</td><td>${esc(l.slice(i + 1))}</td></tr>`; }).join('')
    + `</table><p><a href="${ADMIN_URL}">開啟會務後台</a></p>`;
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      from: FROM,
      to: [NOTIFY_EMAIL],
      reply_to: r.email ?? undefined,
      subject: `【補發收據申請】${r.applicant_name}（${REASON[r.reason] ?? r.reason}）`,
      html,
      text: ['收到一筆補發收據申請：', ...lines, '', `後台：${ADMIN_URL}`].join('\n'),
    }),
  });
  if (!res.ok) console.error('resend failed', res.status, await res.text());
  return res.ok;
}

async function lineRecipients(): Promise<string[]> {
  const r = await fetch(`${SB_URL}/rest/v1/tada_line_users?is_admin=eq.true&select=user_id`, { headers: SB_HEADERS });
  const rows: { user_id: string }[] = r.ok ? await r.json() : [];
  return Array.from(new Set([...rows.map((x) => x.user_id), ...EXTRA_LINE_TO])).filter(Boolean);
}

async function pushLine(to: string[], r: ReceiptRequest): Promise<number> {
  if (!LINE_TOKEN || !to.length) return 0;
  const text = ['🧾 新的補發收據申請', '', ...summaryLines(r), '', `處理：${ADMIN_URL}`].join('\n');
  let sent = 0;
  for (const id of to) {
    const res = await fetch('https://api.line.me/v2/bot/message/push', {
      method: 'POST',
      headers: { Authorization: `Bearer ${LINE_TOKEN}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ to: id, messages: [{ type: 'text', text: text.slice(0, 4900) }] }),
    });
    if (res.ok) sent++;
    else console.error('line push failed', res.status, await res.text());
  }
  return sent;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ ok: false, error: 'method_not_allowed' }, 405);

  const since = new Date(Date.now() - LOOKBACK_HOURS * 3600 * 1000).toISOString();
  const q = `${SB_URL}/rest/v1/tada_receipt_requests?notified_at=is.null&created_at=gte.${encodeURIComponent(since)}`
    + `&order=created_at.asc&limit=${MAX_PER_CALL}&select=*`;
  const res = await fetch(q, { headers: SB_HEADERS });
  if (!res.ok) return json({ ok: false, error: 'query_failed' }, 500);
  const pending: ReceiptRequest[] = await res.json();
  if (!pending.length) return json({ ok: true, notified: 0 });

  const to = await lineRecipients();
  let notified = 0;
  for (const r of pending) {
    // 先佔位：只有 notified_at 仍為空的那一次呼叫能寫入，併發呼叫不會重複寄
    const claim = await fetch(`${SB_URL}/rest/v1/tada_receipt_requests?id=eq.${r.id}&notified_at=is.null`, {
      method: 'PATCH',
      headers: { ...SB_HEADERS, Prefer: 'return=representation' },
      body: JSON.stringify({ notified_at: new Date().toISOString() }),
    });
    const claimed = claim.ok ? await claim.json() : [];
    if (!claimed.length) continue;
    const mailed = await sendEmail(r);
    const pushed = await pushLine(to, r);
    if (!mailed && !pushed) {
      // 兩個管道都失敗：清掉佔位，下次呼叫再試
      await fetch(`${SB_URL}/rest/v1/tada_receipt_requests?id=eq.${r.id}`, {
        method: 'PATCH', headers: SB_HEADERS, body: JSON.stringify({ notified_at: null }),
      });
      continue;
    }
    notified++;
  }
  return json({ ok: true, notified, line_recipients: to.length });
});
