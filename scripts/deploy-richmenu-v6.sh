#!/usr/bin/env bash
# 部署 LINE Rich Menu v6：訪客/會員三格雙選單
# 訪客（全體預設）：最新消息｜我要入會｜會務相關
# 會員（逐一綁定）：最新消息｜會員證｜會務相關
# 會員名單＝tada_members 中已綁 LINE（line_user_id 非空、未隱藏）者
# 用法：ADMIN_DEPLOY_KEY=<Supabase secret 同值> bash scripts/deploy-richmenu-v6.sh
#   會員名單由 edge function 在伺服器端讀名冊（名冊不開放公開讀取）
set -euo pipefail
: "${ADMIN_DEPLOY_KEY:?請先設定 ADMIN_DEPLOY_KEY（與 Supabase Edge Function secret 相同）}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PAYLOAD=$(python3 - "$DIR" <<'PYEOF'
import base64, json, sys
d = sys.argv[1]
def pack(name):
    return {"richmenu": json.load(open(f"{d}/assets/richmenu/{name}.json")),
            "image_b64": base64.b64encode(open(f"{d}/assets/richmenu/{name}.png", "rb").read()).decode()}
print(json.dumps({"mode": "pair", "guest": pack("guest3"), "member": pack("member3")}))
PYEOF
)
echo "$PAYLOAD" | curl -s -X POST "https://ldjugtfxtxnpvkqvjxew.supabase.co/functions/v1/richmenu-deploy" \
  -H "Content-Type: application/json" -H "x-deploy-key: $ADMIN_DEPLOY_KEY" --data-binary @-
echo
