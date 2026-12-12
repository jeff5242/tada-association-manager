/**
 * 用 g0v 公司登記 API 幫會員名冊補統一編號。
 *   https://company.g0v.ronny.tw/
 *
 * 預設是**只查不寫**：產出對照表讓人先看過。統編要拿來做身分驗證，
 * 寫錯一筆等於那位會員報不了到，甚至比對到別人——不該全自動。
 *
 * 分類：
 *   exact   公司名稱正規化後完全相符，且只對到一家 → 可以直接寫回
 *   review  對到多家、或名稱不完全相符           → 需要人工確認
 *   none    查無                                  → 多半是農會、產銷班等不在登記資料庫的組織
 *
 * 用法：
 *   node scripts/lookup-tax-id.mjs              # 只查，產出 /tmp/tada-taxid.csv
 *   node scripts/lookup-tax-id.mjs --apply      # 把 exact 的寫回 tada_members.tax_id
 *
 * 產業分群模式（--business，唯讀，不寫資料庫）：
 *   用已有的 8 碼統編抓「經濟部所營事業」與「財政部稅籍行業」，
 *   依農業部科技農企業計畫的申請資格，把公司分成三群：
 *     A  可申請（從事農業相關活動：生產、加工、資材、農產通路）
 *     B  可當輔導單位（資訊、軟體、管理顧問、研發服務）
 *     C  不適用（其他產業、已解散歇業）
 *   另有 ?（登記資料查不到或訊號互相衝突）要人工判斷。
 *   node scripts/lookup-tax-id.mjs --business [--members members.json] [--out industry.csv]
 *   --members 可改吃 `supabase db query --linked -o json` 匯出的名冊，免設 service role key。
 */
import { readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const COMMON = fileURLToPath(new URL('../assets/liff-common.js', import.meta.url))
const OUT = '/tmp/tada-taxid.csv'
const API = 'https://company.g0v.ronny.tw/api/search'
/** 這是志工維護的免費服務，別打太快 */
const DELAY_MS = 350

const js = readFileSync(COMMON, 'utf8')
const SB_URL = js.match(/window\.TADA_SB_URL\s*=\s*['"]([^'"]+)/)?.[1]
// 名冊不開放公開讀取：本機維運腳本需設環境變數 SUPABASE_SERVICE_ROLE_KEY
// （Supabase Dashboard → Project Settings → API Keys；只放本機，切勿進 repo）
const SB_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY || js.match(/window\.TADA_SB_KEY\s*=\s*['"]([^'"]+)/)?.[1]
if (!process.env.SUPABASE_SERVICE_ROLE_KEY) {
  console.warn('⚠ 未設 SUPABASE_SERVICE_ROLE_KEY，以公開金鑰連線：會員名冊讀不到資料')
}
if (!SB_URL || !SB_KEY) throw new Error('assets/liff-common.js 裡找不到 Supabase 設定')
const sbHeaders = { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}` }

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

/**
 * 名稱正規化。
 * 名冊裡寫「祥圃實業(股)公司」，登記資料是「祥圃實業股份有限公司」——
 * 不展開這些縮寫就會全部比不上。
 */
function normalize(raw) {
  return String(raw ?? '')
    .replace(/[！-～]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0)) // 全形轉半形
    .replace(/\s+/g, '')
    .replace(/[（(]股[)）]公司/g, '股份有限公司')
    .replace(/[（(]有[)）]公司/g, '有限公司')
    .replace(/[（(]股[)）]/g, '股份有限公司')
    .replace(/台/g, '臺')          // 臺灣／台灣 兩種寫法都有
    .trim()
}

const digits = (s) => String(s ?? '').replace(/\D/g, '')

async function searchCompany(name) {
  const url = `${API}?q=${encodeURIComponent(name)}`
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const res = await fetch(url, { signal: AbortSignal.timeout(20000) })
      if (res.status === 429) { await sleep(2000 * (attempt + 1)); continue }
      if (!res.ok) return { error: `HTTP ${res.status}` }

      return { items: (await res.json()).data ?? [] }
    } catch (error) {
      if (attempt === 2) return { error: error.message }
      await sleep(1000 * (attempt + 1))
    }
  }

  return { error: '重試耗盡' }
}

/** 登記資料裡公司叫「公司名稱」、商號叫「商業名稱」 */
const entryName = (it) => it['公司名稱'] ?? it['商業名稱'] ?? ''

/** 比對用：把台／臺也統一，避免同一家因為用字不同而比不上 */
const cmpKey = (s) => normalize(s).replace(/臺/g, '台')

/**
 * 產生要送去查的候選字串。
 *
 * 名冊的 company 欄位不是乾淨的公司名——後面常接職稱
 * （「統一超商股份有限公司食材採購經理」「葳蕓企業有限公司 經理」），
 * 也有「(股)公司」這種縮寫。直接把原始字串丟去查會大量落空。
 */
function queryCandidates(raw) {
  const norm = normalize(raw)                    // (股)公司 → 股份有限公司、去空白
  const out = [norm, norm.replace(/臺/g, '台')]

  // 截到公司型態關鍵字為止，丟掉後面的職稱／附註
  const m = norm.match(/^(.*?(?:股份有限公司|有限公司|公司|商行|企業社|工作室|農場|牧場))/)
  if (m) out.push(m[1], m[1].replace(/臺/g, '台'))

  // 去掉括號附註：「青松農場(天下第一菇)」→「青松農場」
  const noParen = norm.replace(/[（(][^）)]*[）)]/g, '')
  if (noParen && noParen !== norm) out.push(noParen, noParen.replace(/臺/g, '台'))

  // 去掉公司型態後綴，只留核心關鍵字（找不到完整名稱時的退路，之後用人名收斂）
  const bare = norm.replace(/(股份有限公司|有限公司|股份公司|企業有限公司|公司|商行|企業社|工作室|農場|牧場|合作社|農會)$/, '')
  if (bare && bare.length >= 2 && bare !== norm) out.push(bare, bare.replace(/臺/g, '台'))

  out.push(String(raw).trim())                   // 最後才試原始字串

  return [...new Set(out.filter((x) => x && x.length >= 2))]
}

/** 會員姓名是否出現在該公司的代表人／董監事／經理人名單（多筆時用來收斂） */
function personMatch(it, memberName) {
  const n = String(memberName ?? '').replace(/\s+/g, '')
  if (n.length < 2) return false
  const names = [it['代表人姓名'], it['公司名稱'], it['商業名稱']]
  for (const key of ['董監事名單', '經理人名單']) {
    const arr = it[key]
    if (Array.isArray(arr)) for (const d of arr) names.push(d?.['姓名'] ?? d?.['姓名 '] ?? '')
  }
  return names.some((f) => String(f ?? '').replace(/\s+/g, '').includes(n))
}

// ───────────────────────── 產業分群（--business） ─────────────────────────

const SHOW_API = 'https://company.g0v.ronny.tw/api/show/'
const BUSINESS_OUT = '/tmp/tada-industry.csv'

/**
 * 農業相關：計畫須知的「農業科技」涵蓋生產、設備資材、檢驗檢測、食品加工、美容保健、
 * 生物技術等，供應鏈下游的通路也在申請表的勾選範圍內，所以食品批發零售一併算進來。
 */
const AGRI_RE = /農|畜|牧|禽|飼|雞|豬|養殖|水產|漁|林業|造林|種苗|園藝|花卉|切花|盆栽|栽培|菇|茶|稻|穀|糧|米|蔬|果|食品|食用|肥料|整地|播種|收穫|肉|蛋|乳|屠宰|罐頭|醃漬|烘焙|糖|醬|調味|油脂|製粉|碾|飲料|酒|蜂|生物技術|動物用藥|獸醫/
/** 經濟部代碼：A 農林漁牧、C1 食品、C201 飼料、C8011 肥料、F101/F201 農畜水產品批發零售 */
const AGRI_CODE_RE = /^(A\d|C1\d|C201|C80111|F101|F201|F102|F203|IG01)/
/** 可當輔導單位的服務業 */
const TECH_RE = /資訊|軟體|電腦|程式設計|系統規劃|系統整合|資料處理|管理顧問|企業管理|研究發展|市場研究|廣告|數位|網際網路|雲端/
/** 名稱就看得出農業屬性的（登記資料只有 ZZ99999 這種空泛項目時的退路） */
const AGRI_NAME_RE = /農|牧場|茶|漁|水產|菇|果|蔬|米|花卉|園藝|蜂|養殖|生技|食品|合作社|種苗|畜/
const NOT_ACTIVE_RE = /解散|廢止|撤銷|歇業|停業|撤回/
/** 申請資格只限公司、商號、合作社；這些組織型態不能當申請單位 */
const NOT_ELIGIBLE_ORG_RE = /財團法人|社團法人|協會|學會|大學|學院|學校|基金會/
/** 農會、產銷班不在須知列舉的組織型態裡，要先問中衛 */
const ASK_ORG_RE = /農會|產銷班/

async function fetchCompany(taxId) {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const res = await fetch(SHOW_API + taxId, { signal: AbortSignal.timeout(20000) })
      if (res.status === 429) { await sleep(2000 * (attempt + 1)); continue }
      if (res.status === 404) return { data: null }
      if (!res.ok) return { error: `HTTP ${res.status}` }

      const body = await res.json()
      const data = body?.data
      return { data: data && Object.keys(data).length ? data : null }
    } catch (error) {
      if (attempt === 2) return { error: error.message }
      await sleep(1000 * (attempt + 1))
    }
  }

  return { error: '重試耗盡' }
}

/** 所營事業資料是 [[代碼, 名稱], …]；商號的營業項目有時是字串 */
function moeaItems(d) {
  const raw = d['所營事業資料'] ?? d['營業項目'] ?? []
  if (typeof raw === 'string') {
    return raw.split(/[\n、,，]/).map((t) => t.trim()).filter(Boolean).map((name) => ({ code: '', name }))
  }
  if (!Array.isArray(raw)) return []

  return raw
    .map((it) => (Array.isArray(it) ? { code: String(it[0] ?? '').trim(), name: String(it[1] ?? '').trim() } : null))
    .filter((it) => it && it.code && it.code !== 'ZZ99999')   // ZZ99999 = 「法令非禁止之業務」，沒有資訊量
}

const taxItems = (d) => (Array.isArray(d['財政部']?.['行業']) ? d['財政部']['行業'] : [])
  .map((it) => ({ code: String(it[0] ?? ''), name: String(it[1] ?? '') }))

const firstLine = (v) => String(v ?? '').split(/\r?\n/)[0].trim()

/**
 * 分群。財政部稅籍行業是公司實際報稅的行業，權重最高；
 * 經濟部所營事業常常登記一長串（台積電也登記了肥料製造），只當輔助。
 */
function classify(d, companyName) {
  if (NOT_ELIGIBLE_ORG_RE.test(companyName)) {
    return { group: 'C', basis: '組織型態不是公司、商號或合作社，不能當申請單位' }
  }
  if (ASK_ORG_RE.test(companyName)) {
    return { group: '?', basis: '農會或產銷班不在須知列舉的組織型態（公司、商號、合作社）裡，要向中衛確認能否申請' }
  }
  if (!d) {
    return AGRI_NAME_RE.test(companyName)
      ? { group: '?', basis: '登記資料查不到；名稱看起來是農業單位（農會、合作社或產銷班要確認是否依法登記）' }
      : { group: '?', basis: '登記資料查不到' }
  }

  const status = firstLine(d['登記現況'] ?? d['公司狀況'] ?? d['商業狀況'])
  if (NOT_ACTIVE_RE.test(status)) return { group: 'C', basis: `登記現況：${status}` }

  const tax = taxItems(d)
  const moea = moeaItems(d)
  const taxAgri = tax.filter((t) => AGRI_RE.test(t.name))
  const taxTech = tax.filter((t) => TECH_RE.test(t.name))
  const moeaAgri = moea.filter((m) => AGRI_CODE_RE.test(m.code) || AGRI_RE.test(m.name))
  const moeaTech = moea.filter((m) => TECH_RE.test(m.name))
  const nameAgri = AGRI_NAME_RE.test(companyName)
  const names = (arr) => arr.slice(0, 3).map((x) => x.name).join('、')

  if (taxAgri.length && !taxTech.length) return { group: 'A', basis: `稅籍行業：${names(taxAgri)}` }
  if (taxTech.length && !taxAgri.length) {
    return moeaAgri.length || nameAgri
      ? { group: '?', basis: `稅籍是 ${names(taxTech)}，但登記或名稱有農業項目：${names(moeaAgri) || companyName}` }
      : { group: 'B', basis: `稅籍行業：${names(taxTech)}` }
  }
  if (taxAgri.length && taxTech.length) return { group: '?', basis: `稅籍同時有農業（${names(taxAgri)}）與資訊顧問（${names(taxTech)}）` }

  // 稅籍沒有訊號（沒資料或是其他行業）
  if (tax.length) {
    return moeaAgri.length >= 2 || nameAgri
      ? { group: '?', basis: `稅籍是 ${names(tax)}，但登記或名稱有農業項目：${names(moeaAgri) || companyName}` }
      : { group: 'C', basis: `稅籍行業：${names(tax)}` }
  }
  if (moeaAgri.length && !moeaTech.length) return { group: 'A', basis: `所營事業：${names(moeaAgri)}（無稅籍資料）` }
  if (moeaTech.length && !moeaAgri.length) return { group: 'B', basis: `所營事業：${names(moeaTech)}（無稅籍資料）` }
  if (nameAgri) return { group: '?', basis: '只有公司名稱看得出農業屬性，登記項目沒有訊號' }

  return { group: 'C', basis: moea.length ? `所營事業：${names(moea)}` : '登記項目只有「法令非禁止之業務」' }
}

function argValue(flag) {
  const i = process.argv.indexOf(flag)
  return i >= 0 ? process.argv[i + 1] : undefined
}

async function loadMembers() {
  const file = argValue('--members')
  if (file) return JSON.parse(readFileSync(file, 'utf8'))

  const res = await fetch(
    `${SB_URL}/rest/v1/tada_members?select=id,member_no,member_type,name,company,title,tax_id,status,hidden&order=member_no.asc`,
    { headers: sbHeaders },
  )
  if (!res.ok) throw new Error(`讀取名冊失敗 HTTP ${res.status}`)

  return res.json()
}

async function runBusiness() {
  const out = argValue('--out') ?? BUSINESS_OUT
  const all = await loadMembers()
  const active = all.filter((m) => !m.hidden && !/退會|退出|停權|註銷/.test(String(m.status ?? '')))

  const byTax = new Map()
  for (const m of active) {
    const tax = digits(m.tax_id)
    if (tax.length !== 8) continue
    byTax.set(tax, [...(byTax.get(tax) ?? []), m])
  }
  const noTax = active.filter((m) => digits(m.tax_id).length !== 8)

  console.log(`在籍 ${active.length} 筆，有 8 碼統編 ${active.length - noTax.length} 筆，共 ${byTax.size} 家公司`)
  console.log(`開始抓登記資料（每筆間隔 ${DELAY_MS}ms）…\n`)

  const rows = []
  for (const [tax, members] of byTax) {
    const r = await fetchCompany(tax)
    await sleep(DELAY_MS)
    const d = r.data
    const registered = d ? entryName(d) || d['財政部']?.['營業人名稱'] || '' : ''
    const company = registered || String(members[0].company ?? '').trim()
    const { group, basis } = r.error ? { group: '?', basis: `查詢失敗：${r.error}` } : classify(d, company)
    rows.push({
      group, basis, tax, company,
      status: d ? firstLine(d['登記現況'] ?? d['公司狀況'] ?? d['商業狀況']) : '',
      taxIndustry: d ? taxItems(d).map((t) => t.name).join('、') : '',
      moea: d ? moeaItems(d).slice(0, 8).map((m) => m.name).join('、') : '',
      members: members.map((m) => {
        const role = d && personMatch(d, m.name) ? '負責人/董監事/經理人' : (m.title || '員工或未確認')
        return `${m.member_no ?? ''} ${m.name ?? ''}（${m.member_type === 'group' ? '團體' : '個人'}，${m.status}，${role}）`
      }).join('；'),
      decisionMaker: d ? members.some((m) => personMatch(d, m.name)) : false,
    })
    process.stdout.write(group === '?' ? '?' : group)
  }

  const order = { A: 0, '?': 1, B: 2, C: 3 }
  rows.sort((a, b) => order[a.group] - order[b.group] || a.company.localeCompare(b.company, 'zh-Hant'))

  const count = (g) => rows.filter((r) => r.group === g).length
  console.log(`\n\n──────── 分群結果 ────────`)
  console.log(`A 可申請         ${count('A')}`)
  console.log(`? 要人工判斷     ${count('?')}`)
  console.log(`B 可當輔導單位   ${count('B')}`)
  console.log(`C 不適用         ${count('C')}`)
  console.log(`（另有 ${noTax.length} 位在籍會員沒有統編，未分群）`)

  const esc = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`
  writeFileSync(out, '﻿' + [
    '群組,判斷依據,統一編號,公司名稱,登記現況,稅籍行業,所營事業(前8項),會員有負責人或董監事,會員',
    ...rows.map((r) => [r.group, r.basis, r.tax, r.company, r.status, r.taxIndustry, r.moea,
                        r.decisionMaker ? '是' : '否', r.members].map(esc).join(',')),
  ].join('\n'), 'utf8')
  console.log(`\n分群表已寫入 ${out}（含會員姓名，勿放進 repo）`)
}

async function main() {
  const apply = process.argv.includes('--apply')
  if (process.argv.includes('--business')) return runBusiness()


  const res = await fetch(
    `${SB_URL}/rest/v1/tada_members?select=id,member_no,member_type,name,company,tax_id,status&order=member_no.asc`,
    { headers: sbHeaders },
  )
  if (!res.ok) throw new Error(`讀取名冊失敗 HTTP ${res.status}`)
  const all = await res.json()

  const active = all.filter((m) => !/退會|退出|停權|註銷/.test(String(m.status ?? '')))
  const targets = active.filter((m) => String(m.company ?? '').trim())

  console.log(`名冊 ${all.length} 筆，在籍 ${active.length} 筆，其中有公司名稱 ${targets.length} 筆`)
  console.log(`已有 8 碼統編：${active.filter((m) => digits(m.tax_id).length === 8).length} 筆`)
  console.log(`\n開始查詢（每筆間隔 ${DELAY_MS}ms）…\n`)

  const rows = []
  let exact = 0, review = 0, none = 0, failed = 0

  for (const [i, m] of targets.entries()) {
    const company = String(m.company).trim()
    const candidates = queryCandidates(company)

    // 逐個候選字串試，累積候選公司（依統編去重）；一有乾淨的單一完全相符就停
    const pool = new Map()
    let usedQuery = '', error = null, cleanExact = null
    for (const q of candidates) {
      const r = await searchCompany(q)
      await sleep(DELAY_MS)
      if (r.error) { error = r.error; break }

      const found = (r.items ?? []).filter((it) => digits(it['統一編號']).length === 8)
      for (const it of found) if (!pool.has(it['統一編號'])) pool.set(it['統一編號'], it)
      const exactly = found.filter((it) => candidates.some((c) => cmpKey(entryName(it)) === cmpKey(c)))
      if (exactly.length === 1) { cleanExact = exactly[0]; usedQuery = q; break }
      if (pool.size > 40) break            // 關鍵字撈太多 → 停手，改用人名收斂
    }

    if (error) {
      failed += 1
      rows.push({ ...m, company, verdict: 'error', tax: '', matched: '', note: error })
      process.stdout.write('!')
      continue
    }

    const items = [...pool.values()]
    const exactHits = items.filter((it) => candidates.some((c) => cmpKey(entryName(it)) === cmpKey(c)))
    const nameHits = items.filter((it) => personMatch(it, m.name))

    if (cleanExact || exactHits.length === 1) {
      const hit = cleanExact || exactHits[0]
      exact += 1
      rows.push({ ...m, company, verdict: 'exact', tax: hit['統一編號'],
                  matched: entryName(hit), note: usedQuery && usedQuery !== normalize(company) ? `查詢字串：${usedQuery}` : '' })
      process.stdout.write('.')
    } else if (nameHits.length === 1) {
      exact += 1                            // 人名對到唯一一家 → 視為可寫回
      rows.push({ ...m, company, verdict: 'name', tax: nameHits[0]['統一編號'],
                  matched: entryName(nameHits[0]), note: `姓名比對代表人/董監事：${m.name}` })
      process.stdout.write('n')
    } else if (items.length) {
      review += 1
      rows.push({ ...m, company, verdict: 'review', tax: items[0]['統一編號'],
                  matched: entryName(items[0]),
                  note: `共 ${items.length} 筆候選；${items.slice(0, 4).map((h) => `${h['統一編號']} ${entryName(h)}`).join(' ｜ ')}` })
      process.stdout.write('?')
    } else {
      none += 1
      rows.push({ ...m, company, verdict: 'none', tax: '', matched: '', note: '查無登記資料' })
      process.stdout.write('x')
    }

    if ((i + 1) % 60 === 0) process.stdout.write(` ${i + 1}/${targets.length}\n`)
  }

  console.log(`\n\n──────── 結果 ────────`)
  console.log(`完全相符 exact   ${exact}\t可直接寫回`)
  console.log(`需人工確認 review ${review}\t對到多家或名稱不一致`)
  console.log(`查無 none        ${none}\t農會、產銷班等不在登記資料庫`)
  console.log(`查詢失敗 error   ${failed}`)

  const esc = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`
  writeFileSync(OUT, '﻿' + [
    '判定,會員編號,類型,姓名,名冊上的公司,查到的名稱,統一編號,原有統編,備註',
    ...rows.map((r) => [r.verdict, r.member_no, r.member_type, r.name, r.company,
                        r.matched, r.tax, r.tax_id ?? '', r.note].map(esc).join(',')),
  ].join('\n'), 'utf8')
  console.log(`\n對照表已寫入 ${OUT}（含公司與姓名，勿放進 repo）`)

  if (!apply) {
    console.log(`\n目前是唯讀模式。確認過 exact 那批之後，加 --apply 才會寫回資料庫。`)

    return
  }

  // ── 寫回：只寫 exact，且只覆蓋原本沒有 8 碼統編的 ──
  const writable = rows.filter(
    (r) => (r.verdict === 'exact' || r.verdict === 'name') && digits(r.tax_id).length !== 8,
  )
  console.log(`\n開始寫回 ${writable.length} 筆（exact＋人名比對，原本已有正確統編的不動）…`)

  let ok = 0, bad = 0
  for (const r of writable) {
    const put = await fetch(`${SB_URL}/rest/v1/tada_members?id=eq.${r.id}`, {
      method: 'PATCH',
      headers: { ...sbHeaders, 'Content-Type': 'application/json', Prefer: 'return=minimal' },
      body: JSON.stringify({ tax_id: r.tax }),
    })
    if (put.ok) { ok += 1; process.stdout.write('.') } else { bad += 1; process.stdout.write('!') }
    await sleep(60)
  }
  console.log(`\n寫回完成：成功 ${ok}、失敗 ${bad}`)
}

main().catch((error) => {
  console.error('\n執行失敗：', error.message)
  process.exit(1)
})
