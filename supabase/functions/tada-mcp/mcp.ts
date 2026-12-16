// MCP（Streamable HTTP，無狀態、只回 JSON）：initialize、tools/list、tools/call、ping。
// 所有工具都不會直接發訊息給會員；發送只發生在管理者於後台核准之後。

import { Staff } from './db.ts';
import {
  ADMIN_URL, cancelNotice, createNotice, getNotice, lineQuota, listNotices, Notice, reach, recipients,
  searchMembers, updateNotice,
} from './notices.ts';
import { describeAudience, json, LIMITS, MEMBER_STATUSES, normalizeAudience } from './util.ts';

const SUPPORTED_VERSIONS = ['2025-11-25', '2025-06-18', '2025-03-26'];

const INSTRUCTIONS = [
  '這是台灣科技農企業發展協會（TADA）的會員通知助理，使用者是協會會務人員。',
  '所有通知都只會建立「草稿」，一定要由管理者在 TADA 後台核准後才會用 Email 或 LINE 發給會員；你沒有辦法直接發送。',
  '建立草稿前：先用 preview_audience 確認收件人數，再把標題、管道、對象人數與完整內文給使用者確認，使用者同意後才呼叫 create_notice_draft。',
  '內文用台灣繁體中文。LINE 內文要短，重點放前三行；Email 要有清楚的主旨。不要捏造日期、地點、金額或連結，使用者沒給的資訊用【待補：…】標出並提醒使用者。',
].join('\n');

const AUDIENCE_SCHEMA = {
  type: 'object',
  description: '收件對象。全部省略＝有效、待續約、榮譽、永久會員（退會會員一律排除）。',
  properties: {
    statuses: { type: 'array', items: { type: 'string', enum: [...MEMBER_STATUSES] }, description: '會員狀態' },
    member_types: { type: 'array', items: { type: 'string', enum: ['personal', 'group'] }, description: 'personal＝個人會員，group＝團體會員' },
    member_nos: { type: 'array', items: { type: 'string' }, maxItems: 500, description: '只發給這些會員編號（可先用 search_members 查）' },
    exclude_member_nos: { type: 'array', items: { type: 'string' }, maxItems: 500, description: '排除這些會員編號' },
  },
  additionalProperties: false,
};

const CONTENT_PROPS = {
  title: { type: 'string', maxLength: LIMITS.title, description: '草稿標題，給管理者辨識用，不會發給會員' },
  channels: { type: 'array', items: { type: 'string', enum: ['email', 'line'] }, minItems: 1, description: '發送管道' },
  audience: AUDIENCE_SCHEMA,
  email_subject: { type: 'string', maxLength: LIMITS.emailSubject, description: 'Email 主旨（選了 email 必填）' },
  email_body: { type: 'string', maxLength: LIMITS.emailBody, description: 'Email 內文，純文字；空一行分段，網址會自動變成連結（選了 email 必填）' },
  line_text: { type: 'string', maxLength: LIMITS.lineText, description: 'LINE 訊息內文，純文字（選了 line 必填）' },
};

const READ_ONLY = { readOnlyHint: true, destructiveHint: false, openWorldHint: false };
const WRITE = { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false };

const TOOLS = [
  {
    name: 'whoami', title: '我的身分',
    description: '查目前登入的會務人員 Email 與角色（admin 管理者／staff 工作人員）。',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false }, annotations: READ_ONLY,
  },
  {
    name: 'preview_audience', title: '預覽收件對象',
    description: '依對象條件計算會員人數、可收 Email 與 LINE 的人數，並列出前 10 位。建立草稿前必須先呼叫。',
    inputSchema: { type: 'object', properties: { audience: AUDIENCE_SCHEMA }, additionalProperties: false },
    annotations: READ_ONLY,
  },
  {
    name: 'search_members', title: '搜尋會員',
    description: '用姓名、公司或會員編號關鍵字找會員（最多 20 筆），取得會員編號以便指定對象。只回傳是否有 Email／LINE，不回傳聯絡資料。',
    inputSchema: {
      type: 'object', properties: { query: { type: 'string', minLength: 1, maxLength: 40 } },
      required: ['query'], additionalProperties: false,
    },
    annotations: READ_ONLY,
  },
  {
    name: 'create_notice_draft', title: '建立通知草稿',
    description: '建立會員通知草稿並通知管理者核准。不會直接發送。呼叫前必須先讓使用者確認內容與對象。',
    inputSchema: { type: 'object', properties: CONTENT_PROPS, required: ['title', 'channels'], additionalProperties: false },
    annotations: WRITE,
  },
  {
    name: 'list_notice_drafts', title: '列出通知草稿',
    description: '列出通知草稿與狀態（pending 待核准、sent 已發送、partial 部分失敗、failed 失敗、rejected 退回、cancelled 已取消）。',
    inputSchema: {
      type: 'object',
      properties: {
        status: { type: 'string', enum: ['pending', 'sending', 'sent', 'partial', 'failed', 'rejected', 'cancelled'] },
        mine: { type: 'boolean', description: '只看自己建立的（預設 true；工作人員一律只看自己的）' },
        limit: { type: 'integer', minimum: 1, maximum: 50 },
      },
      additionalProperties: false,
    },
    annotations: READ_ONLY,
  },
  {
    name: 'get_notice_draft', title: '查看通知草稿',
    description: '查看一份草稿的完整內容、審核意見與發送結果。',
    inputSchema: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'], additionalProperties: false },
    annotations: READ_ONLY,
  },
  {
    name: 'update_notice_draft', title: '修改通知草稿',
    description: '修改「待核准」的草稿；只需要傳要改的欄位。',
    inputSchema: {
      type: 'object', properties: { id: { type: 'string' }, ...CONTENT_PROPS }, required: ['id'], additionalProperties: false,
    },
    annotations: WRITE,
  },
  {
    name: 'cancel_notice_draft', title: '取消通知草稿',
    description: '取消「待核准」的草稿，取消後管理者就不會發送。',
    inputSchema: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'], additionalProperties: false },
    annotations: { ...WRITE, idempotentHint: true },
  },
];

type Args = Record<string, unknown>;

function brief(n: Notice) {
  return {
    id: n.id, title: n.title, status: n.status, channels: n.channels, audience: describeAudience(n.audience),
    created_by: n.created_by, created_at: n.created_at, review_note: n.review_note, sent_at: n.sent_at, result: n.result,
  };
}

async function callTool(staff: Staff, name: string, args: Args): Promise<{ text: string; data: unknown }> {
  switch (name) {
    case 'whoami':
      return { text: `${staff.email}（${staff.role === 'admin' ? '管理者' : '工作人員'}）`, data: staff };

    case 'preview_audience': {
      const audience = normalizeAudience(args.audience);
      const rows = await recipients(audience);
      const r = reach(rows);
      const quota = await lineQuota();
      const sample = rows.slice(0, 10).map((x) => ({ member_no: x.member_no, name: x.name, company: x.company, status: x.status }));
      const quotaText = quota ? `LINE 本月已用 ${quota.used}${quota.limit ? `／上限 ${quota.limit}` : '（不限則數）'} 則。` : '';
      return {
        text: `${describeAudience(audience)}：共 ${r.members} 位會員；${r.email_addresses} 個 Email、${r.line_users} 位綁定 LINE；`
          + `${r.unreachable} 位兩者都沒有。${quotaText}`,
        data: { audience, ...r, line_quota: quota, sample },
      };
    }

    case 'search_members': {
      const rows = await searchMembers(String(args.query ?? ''));
      return { text: `找到 ${rows.length} 位會員${rows.length === 20 ? '（只顯示前 20 位，請縮小關鍵字）' : ''}。`, data: rows };
    }

    case 'create_notice_draft': {
      const { notice, reach: r } = await createNotice(staff, args);
      return {
        text: `已建立草稿「${notice.title}」（id ${notice.id}），對象 ${r.members} 位會員。已通知管理者核准；`
          + `核准前不會發給任何會員。管理者在後台「會員 → 📨 通知草稿」處理：${ADMIN_URL}`,
        data: { ...brief(notice), reach: r },
      };
    }

    case 'list_notice_drafts': {
      const rows = await listNotices(staff, {
        status: args.status as string | undefined, mine: args.mine as boolean | undefined, limit: args.limit as number | undefined,
      });
      return { text: `共 ${rows.length} 份草稿。`, data: rows.map(brief) };
    }

    case 'get_notice_draft': {
      const n = await getNotice(String(args.id ?? ''));
      if (!n) throw new Error('找不到這份草稿');
      if (staff.role !== 'admin' && n.created_by !== staff.email) throw new Error('只能查看自己建立的草稿');
      return { text: `草稿「${n.title}」目前狀態：${n.status}。`, data: n };
    }

    case 'update_notice_draft': {
      const { id, ...patch } = args;
      const n = await updateNotice(staff, String(id ?? ''), patch);
      return { text: `已更新草稿「${n.title}」，仍待管理者核准。`, data: brief(n) };
    }

    case 'cancel_notice_draft': {
      const n = await cancelNotice(staff, String(args.id ?? ''));
      return { text: `已取消草稿「${n.title}」。`, data: brief(n) };
    }
  }
  throw new RpcError(-32602, `沒有這個工具：${name}`);
}

class RpcError extends Error {
  constructor(public code: number, message: string) { super(message); }
}

interface RpcRequest { jsonrpc?: string; id?: string | number | null; method?: string; params?: Record<string, unknown> }

const ok = (id: RpcRequest['id'], result: unknown) => json({ jsonrpc: '2.0', id, result });
const fail = (id: RpcRequest['id'], code: number, message: string) => json({ jsonrpc: '2.0', id: id ?? null, error: { code, message } });

export async function handleMcp(req: Request, staff: Staff): Promise<Response> {
  let msg: RpcRequest;
  try { msg = await req.json(); } catch { return fail(null, -32700, 'Parse error'); }
  if (Array.isArray(msg) || typeof msg !== 'object' || msg === null) return fail(null, -32600, '一次只接受一則 JSON-RPC 訊息');

  // 通知（沒有 id）不需要回應內容
  if (msg.id === undefined || msg.id === null) return new Response(null, { status: 202 });

  try {
    switch (msg.method) {
      case 'initialize': {
        const asked = String(msg.params?.protocolVersion ?? '');
        return ok(msg.id, {
          protocolVersion: SUPPORTED_VERSIONS.includes(asked) ? asked : SUPPORTED_VERSIONS[0],
          capabilities: { tools: { listChanged: false } },
          serverInfo: { name: 'tada-notice', title: 'TADA 會員通知助理', version: '1.0.0' },
          instructions: INSTRUCTIONS,
        });
      }
      case 'ping':
        return ok(msg.id, {});
      case 'tools/list':
        return ok(msg.id, { tools: TOOLS });
      case 'tools/call': {
        const name = String(msg.params?.name ?? '');
        const args = (msg.params?.arguments ?? {}) as Args;
        try {
          const { text, data } = await callTool(staff, name, args);
          return ok(msg.id, {
            content: [{ type: 'text', text: `${text}\n\n${JSON.stringify(data, null, 2)}` }],
          });
        } catch (e) {
          if (e instanceof RpcError) throw e;
          // 工具執行錯誤回給模型看，讓它能修正參數後重試
          return ok(msg.id, { content: [{ type: 'text', text: `錯誤：${e instanceof Error ? e.message : String(e)}` }], isError: true });
        }
      }
      default:
        return fail(msg.id, -32601, `Method not found: ${msg.method}`);
    }
  } catch (e) {
    if (e instanceof RpcError) return fail(msg.id, e.code, e.message);
    console.error('mcp error', e);
    return fail(msg.id, -32603, 'Internal error');
  }
}
