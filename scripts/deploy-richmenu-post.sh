#!/usr/bin/env bash
# 一鍵把 LINE Rich Menu 換成「會後六格」版（member-post.json + member-post.png）
# 用法：ADMIN_DEPLOY_KEY=<Supabase secret 同值> bash scripts/deploy-richmenu-post.sh
set -euo pipefail
: "${ADMIN_DEPLOY_KEY:?請先設定 ADMIN_DEPLOY_KEY（與 Supabase Edge Function secret 相同）}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PAYLOAD=$(python3 - "$DIR" <<'PYEOF'
import base64, json, sys
d = sys.argv[1]
menu = json.load(open(f"{d}/assets/richmenu/member-post.json"))
img = base64.b64encode(open(f"{d}/assets/richmenu/member-post.png", "rb").read()).decode()
print(json.dumps({"richmenu": menu, "image_b64": img}))
PYEOF
)
echo "$PAYLOAD" | curl -s -X POST "https://ldjugtfxtxnpvkqvjxew.supabase.co/functions/v1/richmenu-deploy" \
  -H "Content-Type: application/json" -H "x-deploy-key: $ADMIN_DEPLOY_KEY" --data-binary @-
echo
