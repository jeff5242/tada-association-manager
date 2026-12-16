// 通知草稿：建立、查詢、修改、取消，以及管理者核准後的實際發送。

import { enc, insert, nowIso, patchWhere, rest, rpc, Staff } from './db.ts';
import {
  Audience, chunk, describeAudience, DraftInput, escapeHtml, isEmail, LIMITS, noticeHtml, validateDraft,
} from './util.ts';

const RESEND_KEY = Deno.env.get('RESEND_API_KEY') ?? '';
const LINE_TOKEN = Deno.env.get('LINE_CHANNEL_ACCESS_TOKEN') ?? '';
const FROM = Deno.env.get('MAIL_FROM') ?? '台灣科技農企業發展協會 TADA <service@tada-ai.org.tw>';
export const ADMIN_URL = 'https://tada-ai.org.tw/tada-admin.html';

const RESEND_BATCH = 100;   // Resend 批次上限
const LINE_MULTICAST = 500; // LINE multicast 上限

export interface Recipient {
  member_id: string; member_no: string | null; name: string | null; company: string | null;
  status: string | null; member_type: string | null; email: string | null; line_user_id: string | null;
}

export interface Notice extends DraftInput {
  id: string; status: string; created_by: string; created_at: string; updated_at: string;
  review_note: string | null; reviewed_by: string | null; reviewed_at: string | null;
  sent_at: string | null; result: unknown;
}

export const recipients = (audience: Audience) => rpc<Recipient[]>('tada_notice_recipients', { p_audience: audience });

export function reach(rows: Recipient[]) {
  const emails = new Set(rows.map((r) => r.email).filter(isEmail));
  const lines = new Set(rows.map((r) => r.line_user_id).filter((x): x is string => !!x));
  const neither = rows.filter((r) => !isEmail(r.email) && !r.line_user_id).length;
  return { members: rows.length, email_addresses: emails.size, line_users: lines.size, unreachable: neither };
}

/** 依關鍵字找會員；只回傳是否有 Email／LINE，不把聯絡資料交給模型 */
export async function searchMembers(query: string) {
  const q = query.replace(/[,()*:"\\%]/g, ' ').trim().slice(0, 40);
  if (!q) throw new Error('query 不能空白');
  const like = enc(`*${q}*`);
  const rows = await rest<Array<Record<string, string | null>>>(
    `tada_members?or=(name.ilike.${like},company.ilike.${like},member_no.ilike.${like})`
    + `&hidden=not.is.true&status=not.like.*${enc('退會')}*`
    + '&select=member_no,name,company,status,member_type,email,contact_email,line_user_id&order=member_no&limit=20',
  );
  return rows.map((r) => ({
    member_no: r.member_no, name: r.name, company: r.company, status: r.status, member_type: r.member_type,
    has_email: isEmail((r.email || r.contact_email || '').trim()), has_line: !!r.line_user_id,
  }));
}

/** LINE 本月額度；查不到時回傳 null，不影響其他功能 */
export async function lineQuota(): Promise<{ limit: number | null; used: number } | null> {
  if (!LINE_TOKEN) return null;
  try {
    const h = { Authorization: `Bearer ${LINE_TOKEN}` };
    const [q, c] = await Promise.all([
      fetch('https://api.line.me/v2/bot/message/quota', { headers: h }).then((r) => r.json()),
      fetch('https://api.line.me/v2/bot/message/quota/consumption', { headers: h }).then((r) => r.json()),
    ]);
    return { limit: q.type === 'limited' ? Number(q.value) : null, used: Number(c.totalUsage ?? 0) };
  } catch {
    return null;
  }
}

const SELECT = 'id,title,channels,audience,email_subject,email_body,line_text,status,created_by,created_at,updated_at,'
  + 'review_note,reviewed_by,reviewed_at,sent_at,result';

export async function getNotice(id: string): Promise<Notice | null> {
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new Error('id 格式不正確');
  const rows = await rest<Notice[]>(`tada_notices?id=eq.${id}&select=${SELECT}`);
  return rows[0] ?? null;
}

export async function listNotices(staff: Staff, opts: { status?: string; mine?: boolean; limit?: number }) {
  const parts = [`select=${SELECT}`, 'order=created_at.desc', `limit=${Math.min(Math.max(opts.limit ?? 20, 1), 50)}`];
  if (opts.status) parts.push(`status=eq.${enc(opts.status)}`);
  if (opts.mine !== false || staff.role !== 'admin') parts.push(`created_by=eq.${enc(staff.email)}`);
  return rest<Notice[]>(`tada_notices?${parts.join('&')}`);
}

export async function createNotice(staff: Staff, raw: Record<string, unknown>) {
  const input = validateDraft(raw);
  const rows = await recipients(input.audience);
  const r = reach(rows);
  if (r.members === 0) throw new Error('這個對象條件找不到任何會員，草稿沒有建立。請先用 preview_audience 調整條件。');
  const [notice] = await insert<Notice>('tada_notices', { ...input, created_by: staff.email, created_via: 'mcp' });
  await notifyAdmins(notice, r).catch((e) => console.error('notify admins failed', e));
  return { notice, reach: r };
}

/** 只能改待核准的草稿；staff 只能改自己的，admin 可以改任何人的 */
export async function updateNotice(staff: Staff, id: string, patch: Record<string, unknown>) {
  const current = await getNotice(id);
  if (!current) throw new Error('找不到這份草稿');
  const merged = { ...current, ...patch };
  const input = validateDraft(merged as unknown as Record<string, unknown>);
  const owner = staff.role === 'admin' ? '' : `&created_by=eq.${enc(staff.email)}`;
  const rows = await patchWhere<Notice>('tada_notices', `id=eq.${id}&status=eq.pending${owner}`,
    { ...input, updated_at: nowIso() });
  if (!rows[0]) throw new Error('只能修改「待核准」而且是你建立的草稿');
  return rows[0];
}

export async function cancelNotice(staff: Staff, id: string) {
  const owner = staff.role === 'admin' ? '' : `&created_by=eq.${enc(staff.email)}`;
  const rows = await patchWhere<Notice>('tada_notices', `id=eq.${id}&status=eq.pending${owner}`,
    { status: 'cancelled', updated_at: nowIso() });
  if (!rows[0]) throw new Error('只能取消「待核准」而且是你建立的草稿');
  return rows[0];
}

// ── 通知管理者有新草稿 ──────────────────────────────────────────────────
async function notifyAdmins(n: Notice, r: ReturnType<typeof reach>) {
  const channels = n.channels.map((c) => (c === 'email' ? 'Email' : 'LINE')).join('、');
  const lines = [
    '📨 新的會員通知草稿待核准', '',
    `標題：${n.title}`, `建立者：${n.created_by}`, `管道：${channels}`,
    `對象：${describeAudience(n.audience)}（${r.members} 位會員）`, '',
    `請到後台「會員 → 📨 通知草稿」核准：${ADMIN_URL}`,
  ];
  const text = lines.join('\n');

  const admins = await rest<{ email: string }[]>('tada_staff?role=eq.admin&active=is.true&select=email');
  if (RESEND_KEY && admins.length) {
    await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        from: FROM, to: admins.map((a) => a.email), subject: `[待核准] 會員通知：${n.title}`.slice(0, LIMITS.emailSubject),
        text, html: `<div style="font-family:system-ui,sans-serif;line-height:1.8;">${escapeHtml(text).replace(/\n/g, '<br>')}</div>`,
      }),
    });
  }
  const lineAdmins = await rest<{ user_id: string }[]>('tada_line_users?is_admin=is.true&select=user_id');
  if (LINE_TOKEN && lineAdmins.length) {
    await fetch('https://api.line.me/v2/bot/message/multicast', {
      method: 'POST',
      headers: { Authorization: `Bearer ${LINE_TOKEN}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ to: lineAdmins.map((a) => a.user_id), messages: [{ type: 'text', text }] }),
    });
  }
}

// ── 管理者核准／退回 ────────────────────────────────────────────────────
export async function reviewNotice(admin: Staff, id: string, action: string, note: string, seenUpdatedAt = '') {
  if (admin.role !== 'admin') throw new Error('只有管理者可以核准或退回');
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new Error('id 格式不正確');
  const reviewNote = note.trim().slice(0, 500) || null;

  if (action === 'reject') {
    const rows = await patchWhere<Notice>('tada_notices', `id=eq.${id}&status=eq.pending`, {
      status: 'rejected', review_note: reviewNote, reviewed_by: admin.email, reviewed_at: nowIso(), updated_at: nowIso(),
    });
    if (!rows[0]) throw new Error('這份草稿已經不是「待核准」狀態');
    return rows[0];
  }
  if (action !== 'approve') throw new Error('action 只能是 approve 或 reject');

  // 先把狀態從 pending 改成 sending：同時按兩次核准，只有一次會成功。
  // 帶上管理者看到的 updated_at：草稿在查看後被改過，就不發送，避免核准到沒看過的內容。
  const seen = seenUpdatedAt ? `&updated_at=eq.${enc(seenUpdatedAt)}` : '';
  const rows = await patchWhere<Notice>('tada_notices', `id=eq.${id}&status=eq.pending${seen}`, {
    status: 'sending', review_note: reviewNote, reviewed_by: admin.email, reviewed_at: nowIso(), updated_at: nowIso(),
  });
  const notice = rows[0];
  if (!notice) throw new Error('草稿已經不是「待核准」，或在你查看後被修改過。請重新載入後再核准');

  let result: SendResult;
  try {
    result = await sendNotice(notice);
  } catch (e) {
    // 發送途中出錯也要離開 sending，否則草稿會卡住；已送出的部分看發信中心
    const [failedRow] = await patchWhere<Notice>('tada_notices', `id=eq.${id}`, {
      status: 'failed', result: { errors: [String(e instanceof Error ? e.message : e)] }, updated_at: nowIso(),
    });
    return failedRow;
  }
  const failed = result.email.failed + result.line.failed;
  const sent = result.email.sent + result.line.sent;
  const status = failed === 0 ? 'sent' : sent > 0 ? 'partial' : 'failed';
  const [done] = await patchWhere<Notice>('tada_notices', `id=eq.${id}`,
    { status, result, sent_at: nowIso(), updated_at: nowIso() });
  return done;
}

interface ChannelResult { targets: number; sent: number; failed: number }
interface SendResult { email: ChannelResult; line: ChannelResult; errors: string[] }

async function sendNotice(n: Notice): Promise<SendResult> {
  const rows = await recipients(n.audience);
  const result: SendResult = {
    email: { targets: 0, sent: 0, failed: 0 }, line: { targets: 0, sent: 0, failed: 0 }, errors: [],
  };
  if (n.channels.includes('email')) await sendEmails(n, rows, result);
  if (n.channels.includes('line')) await sendLine(n, rows, result);
  return result;
}

async function sendEmails(n: Notice, rows: Recipient[], out: SendResult) {
  const byEmail = new Map<string, Recipient>();
  for (const r of rows) if (isEmail(r.email) && !byEmail.has(r.email)) byEmail.set(r.email, r);
  const targets = [...byEmail.values()];
  out.email.targets = targets.length;
  if (!targets.length) return;
  if (!RESEND_KEY) { out.email.failed = targets.length; out.errors.push('RESEND_API_KEY 未設定'); return; }

  const html = noticeHtml(n.email_subject!, n.email_body!);
  for (const [i, group] of chunk(targets, RESEND_BATCH).entries()) {
    const res = await fetch('https://api.resend.com/emails/batch', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json',
        'Idempotency-Key': `notice-${n.id}-${i}`,   // 重試時不會重複寄
      },
      body: JSON.stringify(group.map((r) => ({ from: FROM, to: [r.email], subject: n.email_subject, html, text: n.email_body }))),
    });
    const data = await res.json().catch(() => ({})) as { data?: { id: string }[]; message?: string };
    if (!res.ok) {
      out.email.failed += group.length;
      out.errors.push(`Email 第 ${i + 1} 批失敗：HTTP ${res.status} ${data.message ?? ''}`.trim());
      continue;
    }
    out.email.sent += group.length;
    await logMail(group.map((r, k) => ({
      category: 'notice', to_email: r.email, name: r.name, member_no: r.member_no, subject: n.email_subject,
      resend_id: data.data?.[k]?.id ?? null, status: 'sent', payload: { notice_id: n.id },
    })));
  }
}

async function sendLine(n: Notice, rows: Recipient[], out: SendResult) {
  const ids = [...new Set(rows.map((r) => r.line_user_id).filter((x): x is string => !!x))];
  out.line.targets = ids.length;
  if (!ids.length) return;
  if (!LINE_TOKEN) { out.line.failed = ids.length; out.errors.push('LINE_CHANNEL_ACCESS_TOKEN 未設定'); return; }

  for (const [i, group] of chunk(ids, LINE_MULTICAST).entries()) {
    const res = await fetch('https://api.line.me/v2/bot/message/multicast', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${LINE_TOKEN}`, 'Content-Type': 'application/json',
        'X-Line-Retry-Key': crypto.randomUUID(),
      },
      body: JSON.stringify({ to: group, messages: [{ type: 'text', text: n.line_text }] }),
    });
    const ok = res.ok;
    const detail = ok ? '' : await res.text();
    if (ok) out.line.sent += group.length;
    else { out.line.failed += group.length; out.errors.push(`LINE 第 ${i + 1} 批失敗：HTTP ${res.status} ${detail.slice(0, 200)}`); }
    await logMail([{
      category: 'line_notice', to_email: 'LINE 指定對象', name: `指定多人（${group.length} 位）`,
      subject: `[LINE通知] ${n.title}`.slice(0, 120), status: ok ? 'sent' : 'failed', error: ok ? null : detail.slice(0, 500),
      line_request_id: res.headers.get('x-line-request-id'), payload: { notice_id: n.id },
    }]);
  }
}

/** 寫進後台「發信中心」；payload 欄位還沒建立時退回不帶 payload，記錄失敗不影響已寄出的訊息 */
async function logMail(rows: Record<string, unknown>[]) {
  try {
    await insert('tada_mail_log', rows);
  } catch (e) {
    if (/payload|line_request_id/.test(String(e))) {
      const slim = rows.map(({ payload: _p, line_request_id: _l, ...rest }) => rest);
      await insert('tada_mail_log', slim).catch((err) => console.error('mail log failed', err));
    } else {
      console.error('mail log failed', e);
    }
  }
}
