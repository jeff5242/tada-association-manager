// 驗證呼叫者是已登入、且在 tada_staff 名單內的管理者／工作人員。
//
// 作法：拿呼叫者自己的權杖去打 tada_my_role RPC。PostgREST 會驗證 JWT 簽章，
// 偽造或過期的權杖拿不到角色；公開金鑰（未登入）回傳 null。
// 這樣不用在 edge function 裡另外處理 JWT 金鑰，規則只維護在資料庫一處。

export type Role = 'admin' | 'staff';

const RANK: Record<Role, number> = { staff: 1, admin: 2 };

export async function roleOf(req: Request): Promise<Role | null> {
  const auth = req.headers.get('authorization') ?? '';
  if (!/^Bearer\s+eyJ/i.test(auth)) return null;            // 不是 JWT（例如公開金鑰）就不必查
  const url = Deno.env.get('SUPABASE_URL');
  const anon = Deno.env.get('SUPABASE_ANON_KEY');
  if (!url || !anon) return null;
  try {
    const r = await fetch(`${url}/rest/v1/rpc/tada_my_role`, {
      method: 'POST',
      headers: { apikey: anon, Authorization: auth, 'Content-Type': 'application/json' },
      body: '{}',
    });
    if (!r.ok) return null;
    const role = await r.json();
    return role === 'admin' || role === 'staff' ? role : null;
  } catch (_) {
    return null;
  }
}

/** 角色足夠回傳 true；staff 需求 admin 也符合。 */
export async function hasRole(req: Request, need: Role): Promise<boolean> {
  const role = await roleOf(req);
  return role !== null && RANK[role] >= RANK[need];
}
