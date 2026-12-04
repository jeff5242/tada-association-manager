#!/usr/bin/env node
// 全站靜態檢查（零相依，Node 18+）。
//   node scripts/verify.mjs          → 只做本機檢查（不連網）
//   node scripts/verify.mjs --live   → 另外用公開金鑰對正式 Supabase 做唯讀檢查
//
// 結果分三種：PASS／FAIL（結束碼 1）／WARN（已知問題，對應 Task.md 的任務編號，不讓結束碼變紅）。
// 測試案例清單在 .claude/dashboard.json，編號 T-xxx 與這裡的 check 名稱一一對應。

import { execFileSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import vm from 'node:vm'

const ROOT = new URL('..', import.meta.url).pathname
const IS_LIVE = process.argv.includes('--live')

// 公開金鑰本來就寫在前端（anon / publishable），不是秘密
const SB_URL = 'https://ldjugtfxtxnpvkqvjxew.supabase.co/rest/v1'
const SB_KEY = 'sb_publishable_08XiE2fH7iY_nlr_K4NQ4w_kJZPkjnj'

// 後台與內部工具：不可被搜尋引擎索引
const PRIVATE_PATHS = [
  '/tada-admin.html', '/attendance/', '/ballot/', '/scan/', '/checkin/',
  '/vote/', '/runoff/', '/election-report/', '/print/', '/receipt/', '/namecard/', '/portal.html', '/docs/',
]

// 金鑰樣式：Supabase PAT、Supabase secret key、Resend key、service_role JWT（payload 含 "service_role"）
const SECRET_PATTERNS = [
  { name: 'Supabase PAT', re: /sbp_[0-9a-f]{30,}/ },
  { name: 'Supabase secret key', re: /sb_secret_[A-Za-z0-9_-]{10,}/ },
  { name: 'Resend API key', re: /\bre_[A-Za-z0-9]{8,}_[A-Za-z0-9]{16,}/ },
  { name: 'service_role JWT', re: /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]*c2VydmljZV9yb2xl/ },
]

const NON_JS_TYPES = /^(application\/(ld\+)?json|importmap|text\/(template|x-[\w-]+|html|plain))$/i

const results = []
const record = (id, status, detail = '') => results.push({ id, status, detail })

const tracked = (...patterns) =>
  execFileSync('git', ['ls-files', '-z', '--', ...patterns], { cwd: ROOT, encoding: 'utf8' })
    .split('\0')
    .filter(Boolean)

const read = (rel) => readFileSync(join(ROOT, rel), 'utf8')

// ── T-STATIC-01 內嵌 <script> 語法 ─────────────────────────────────────────
const checkInlineScripts = () => {
  const tmp = mkdtempSync(join(tmpdir(), 'tada-verify-'))
  const errors = []
  let count = 0
  try {
    for (const file of tracked('*.html')) {
      const html = read(file)
      for (const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
        const attrs = m[1] ?? ''
        const code = m[2] ?? ''
        if (/\bsrc\s*=/.test(attrs) || !code.trim()) continue
        const type = /\btype\s*=\s*["']?([^"'\s>]+)/i.exec(attrs)?.[1] ?? ''
        if (NON_JS_TYPES.test(type)) continue
        count += 1
        const line = html.slice(0, m.index).split('\n').length
        if (type === 'module') {
          const path = join(tmp, `s${count}.mjs`)
          writeFileSync(path, code)
          try {
            execFileSync(process.execPath, ['--check', path], { stdio: 'pipe' })
          } catch (e) {
            errors.push(`${file}:${line} ${String(e.stderr).split('\n').find((l) => /Error/.test(l)) ?? 'module syntax error'}`)
          }
          continue
        }
        try {
          new vm.Script(code, { filename: `${file}:${line}` })
        } catch (e) {
          errors.push(`${file}:${line} ${e.message}`)
        }
      }
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true })
  }
  record('T-STATIC-01 內嵌 script 語法', errors.length ? 'FAIL' : 'PASS',
    errors.length ? errors.join('\n') : `${count} 段`)
}

// ── T-STATIC-02 站內相對連結 ──────────────────────────────────────────────
const checkLinks = () => {
  const broken = []
  for (const file of tracked('*.html')) {
    const html = read(file)
    for (const m of html.matchAll(/\b(?:href|src)\s*=\s*"([^"]+)"/gi)) {
      const raw = m[1] ?? ''
      if (/^([a-z][a-z0-9+.-]*:|\/\/|#)/i.test(raw)) continue
      if (/\$\{|['+{]/.test(raw)) continue                  // JS 字串拼接出來的網址，靜態無法判斷
      // 用瀏覽器的解析規則：根目錄的 ../ 會被夾回根目錄（GitHub Pages 實際行為）
      const { pathname } = new URL(raw, `https://site/${file}`)
      const rel = decodeURIComponent(pathname).replace(/^\//, '')
      const target = join(ROOT, rel.endsWith('/') || rel === '' ? `${rel}index.html` : rel)
      if (!existsSync(target)) broken.push(`${file} → ${raw}`)
    }
  }
  const unique = [...new Set(broken)]
  record('T-STATIC-02 站內連結', unique.length ? 'FAIL' : 'PASS', unique.join('\n'))
}

// ── T-STATIC-03 robots.txt 擋住後台與選務頁 ───────────────────────────────
const checkRobots = () => {
  const robots = read('robots.txt')
  const missing = PRIVATE_PATHS.filter((p) => !robots.includes(`Disallow: ${p}`))
  record('T-STATIC-03 robots 不索引後台', missing.length ? 'FAIL' : 'PASS', missing.join(', '))
}

// ── T-SEC-01 repo 不含金鑰 ─────────────────────────────────────────────────
const checkSecrets = () => {
  const hits = []
  for (const file of tracked()) {
    if (/\.(png|jpe?g|gif|webp|ico|pdf|docx?|pptx?|xlsx?|woff2?|ttf|otf|mp4|zip)$/i.test(file)) continue
    const text = read(file)
    for (const { name, re } of SECRET_PATTERNS) if (re.test(text)) hits.push(`${file}: ${name}`)
  }
  record('T-SEC-01 repo 不含金鑰', hits.length ? 'FAIL' : 'PASS', hits.join('\n'))
}

// ── T-SEC-02 含個資檔案不入版控 ───────────────────────────────────────────
// 空白表單範本（無個人資料），刻意保留在版控
const BLANK_TEMPLATES = new Set([
  'docs/TADA入會申請書-(個人).docx',
  'docs/TADA入會申請書-(團體)(N).docx',
  'docs/第五屆會費通知書-個人.docx',
  'docs/第五屆會費通知書-團體.docx',
])

const checkPiiIgnored = () => {
  const leaked = tracked('supabase/*_seed.sql', 'docs/*.docx', 'docs/*.pdf', 'docs/*.xlsx', '*.csv')
    .filter((file) => !BLANK_TEMPLATES.has(file))
  record('T-SEC-02 個資檔不入版控', leaked.length ? 'FAIL' : 'PASS', leaked.join('\n'))
}

// ── T-SEC-03 SECURITY DEFINER 函式要固定 search_path（已知問題 → SEC-03）────
const checkSearchPath = () => {
  const offenders = []
  for (const file of tracked('supabase/*.sql')) {
    const sql = read(file)
    const definers = (sql.match(/SECURITY DEFINER/gi) ?? []).length
    const pinned = (sql.match(/SET\s+search_path/gi) ?? []).length
    if (definers > pinned) offenders.push(`${file}（${definers - pinned}）`)
  }
  record('T-SEC-03 SECURITY DEFINER 固定 search_path', offenders.length ? 'WARN' : 'PASS',
    offenders.length ? `→ Task SEC-03，${offenders.length} 個檔案：${offenders.join('、')}` : '')
}

// ── 線上唯讀檢查（--live）────────────────────────────────────────────────
const rest = async (path) => {
  const r = await fetch(`${SB_URL}/${path}`, {
    headers: { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, Prefer: 'count=exact' },
  })
  const total = Number((r.headers.get('content-range') ?? '').split('/')[1])
  const body = await r.json().catch(() => null)
  return { ok: r.ok, status: r.status, total: Number.isFinite(total) ? total : null, body }
}

const checkLive = async () => {
  // 同時只能有一個場次在 checkin/open，否則綁定/報到 RPC 會抓到錯的場次
  const open = await rest('tada_v_election?select=id,status&status=in.(checkin,open)')
  const openCount = Array.isArray(open.body) ? open.body.length : -1
  record('T-LIVE-01 至多一個進行中場次', open.ok && openCount <= 1 ? 'PASS' : 'FAIL',
    open.ok ? `${openCount} 個` : `HTTP ${open.status}`)

  // 匿名選票 token 表不可被公開金鑰讀出
  const tokens = await rest('tada_v_tokens?select=*&limit=1')
  const isSealed = !tokens.ok || (Array.isArray(tokens.body) && tokens.body.length === 0)
  record('T-LIVE-02 選票 token 不可公開讀取', isSealed ? 'PASS' : 'FAIL',
    tokens.ok ? `回傳 ${tokens.body?.length ?? 0} 筆` : `HTTP ${tokens.status}`)

  // 會員個資表不應能用公開金鑰讀出（對應 Task SEC-01）
  const exposed = []
  for (const table of ['tada_members', 'tada_applications', 'tada_payments', 'tada_v_members']) {
    const r = await rest(`${table}?select=id&limit=1`)
    if (r.ok && (r.total ?? 0) > 0) exposed.push(`${table} ${r.total} 筆`)
  }
  record('T-LIVE-03 會員個資不可公開讀取', exposed.length ? 'WARN' : 'PASS',
    exposed.length ? `→ Task SEC-01：${exposed.join('、')}` : '')
}

const MARK = { PASS: '✅', FAIL: '❌', WARN: '⚠️ ' }

const main = async () => {
  checkInlineScripts()
  checkLinks()
  checkRobots()
  checkSecrets()
  checkPiiIgnored()
  checkSearchPath()
  if (IS_LIVE) await checkLive()

  for (const { id, status, detail } of results) {
    console.log(`${MARK[status]} ${id}${detail && status === 'PASS' ? `（${detail}）` : ''}`)
    if (detail && status !== 'PASS') console.log(detail.split('\n').map((l) => `     ${l}`).join('\n'))
  }
  const failed = results.filter((r) => r.status === 'FAIL').length
  const warned = results.filter((r) => r.status === 'WARN').length
  console.log(`\n${results.length} 項：${results.length - failed - warned} 通過、${warned} 已知問題、${failed} 失敗`)
  process.exit(failed ? 1 : 0)
}

main().catch((e) => {
  console.error(e)
  process.exit(2)
})
