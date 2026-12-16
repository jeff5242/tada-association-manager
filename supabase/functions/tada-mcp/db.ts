// 以 service role 存取 PostgREST。這支函式的所有寫入都經過這裡。

export const SB_URL = Deno.env.get('SUPABASE_URL') ?? '';
const SRK = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const ANON = Deno.env.get('SUPABASE_ANON_KEY') ?? '';

const HEADERS = { apikey: SRK, Authorization: `Bearer ${SRK}`, 'Content-Type': 'application/json' };

export class DbError extends Error {
  constructor(public status: number, public body: string) {
    super(`資料庫錯誤 HTTP ${status}：${body.slice(0, 300)}`);
  }
}

/** PostgREST 請求；失敗時拋出 DbError，呼叫端決定怎麼回應 */
export async function rest<T = unknown>(path: string, init: RequestInit = {}): Promise<T> {
  const res = await fetch(`${SB_URL}/rest/v1/${path}`, {
    ...init,
    headers: { ...HEADERS, ...(init.headers as Record<string, string> | undefined) },
  });
  const body = await res.text();
  if (!res.ok) throw new DbError(res.status, body);
  return (body ? JSON.parse(body) : null) as T;
}

export const nowIso = () => new Date().toISOString();
export const enc = encodeURIComponent;

/** 有條件地更新並回傳更新到的列；條件不成立時回傳空陣列（用來做原子的狀態轉換） */
export function patchWhere<T>(table: string, filter: string, body: Record<string, unknown>): Promise<T[]> {
  return rest<T[]>(`${table}?${filter}`, {
    method: 'PATCH',
    headers: { Prefer: 'return=representation' },
    body: JSON.stringify(body),
  });
}

export function insert<T>(table: string, rows: Record<string, unknown> | Record<string, unknown>[]): Promise<T[]> {
  return rest<T[]>(table, { method: 'POST', headers: { Prefer: 'return=representation' }, body: JSON.stringify(rows) });
}

export function rpc<T>(fn: string, args: Record<string, unknown>): Promise<T> {
  return rest<T>(`rpc/${fn}`, { method: 'POST', body: JSON.stringify(args) });
}

export type Role = 'admin' | 'staff';
export interface Staff { email: string; role: Role }

/** 只認 tada_staff 名單內、仍在職的人；每次都即時查，停權立刻生效 */
export async function activeStaff(email: string): Promise<Staff | null> {
  const rows = await rest<{ email: string; role: Role }[]>(
    `tada_staff?email=eq.${enc(email.toLowerCase())}&active=is.true&select=email,role`,
  );
  return rows[0] ?? null;
}

/** 後台登入者（Supabase Auth 權杖）→ 會務人員身分；權杖無效或不在名單回傳 null */
export async function staffFromSupabaseJwt(req: Request): Promise<Staff | null> {
  const auth = req.headers.get('authorization') ?? '';
  if (!/^Bearer\s+eyJ/i.test(auth)) return null;
  const res = await fetch(`${SB_URL}/auth/v1/user`, { headers: { apikey: ANON, Authorization: auth } });
  if (!res.ok) return null;
  const user = await res.json().catch(() => null) as { email?: string } | null;
  return user?.email ? activeStaff(user.email) : null;
}
