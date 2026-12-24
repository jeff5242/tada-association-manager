// TADA 後台／工作人員頁共用登入（Supabase Auth，直接打 REST，不載 supabase-js）。
//
//   <script src="/assets/tada-auth.js"></script>
//   TadaAuth.gate({ need: 'admin' }).then(({ email, role }) => { ...開始載資料... })
//   fetch(url, { headers: TadaAuth.headers() })      // 帶登入者權杖，RLS 依角色放行
//
// 登入方式：Email 驗證碼／登入連結（寄到信箱，免密碼），
// 或 Email＋密碼（現場共用帳號，報到機也用這組）。
// 不提供 Google 登入：Supabase Auth 與 HiMitsu 共用，Google provider 沒有開，也不在這裡開。
// 角色由資料庫 tada_staff 決定（tada_my_role RPC），前端只負責顯示，真正把關在 RLS。
// 工作階段存 localStorage，同網域各頁共用；權杖到期前 5 分鐘自動換新。
(function () {
  'use strict';

  var SB_URL = window.TADA_SB_URL || 'https://ldjugtfxtxnpvkqvjxew.supabase.co';
  var SB_KEY = window.TADA_SB_KEY || 'sb_publishable_08XiE2fH7iY_nlr_K4NQ4w_kJZPkjnj';
  var STORE_KEY = 'tada_auth_session';
  var REFRESH_MARGIN_S = 300;
  var CHECK_EVERY_MS = 60 * 1000;
  var ROLE_RANK = { staff: 1, admin: 2 };
  var ROLE_LABEL = { admin: '管理者', staff: '工作人員' };

  var session = null;      // { access_token, refresh_token, expires_at, email }
  var refreshing = null;   // 進行中的換新 Promise，避免同時換兩次

  function load() {
    try { return JSON.parse(localStorage.getItem(STORE_KEY) || 'null'); } catch (e) { return null; }
  }
  function save(s) {
    session = s;
    try {
      if (s) localStorage.setItem(STORE_KEY, JSON.stringify(s));
      else localStorage.removeItem(STORE_KEY);
    } catch (e) { /* 私密視窗等情況存不了，只影響換頁後要重登 */ }
  }
  function nowS() { return Math.floor(Date.now() / 1000); }

  function emailFromJwt(token) {
    try {
      var part = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
      var json = decodeURIComponent(escape(atob(part)));
      return (JSON.parse(json).email || '').toLowerCase();
    } catch (e) { return ''; }
  }

  function fromTokenResponse(t) {
    return {
      access_token: t.access_token,
      refresh_token: t.refresh_token,
      expires_at: Number(t.expires_at) || nowS() + Number(t.expires_in || 3600),
      email: ((t.user && t.user.email) || emailFromJwt(t.access_token)).toLowerCase(),
    };
  }

  async function tokenRequest(grant, body) {
    var r = await fetch(SB_URL + '/auth/v1/token?grant_type=' + grant, {
      method: 'POST',
      headers: { apikey: SB_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    var data = await r.json().catch(function () { return {}; });
    if (!r.ok) {
      var err = new Error(data.error_description || data.msg || data.error || ('HTTP ' + r.status));
      err.status = r.status;
      throw err;
    }
    return fromTokenResponse(data);
  }

  // 別的分頁換新過權杖時，localStorage 裡的會比記憶體裡的新：改用它，不要拿舊的 refresh token 去換
  function adoptStored() {
    var stored = load();
    if (stored && stored.refresh_token && (!session || stored.expires_at > session.expires_at)) session = stored;
    return session;
  }

  // 伺服器明確拒絕（4xx）才登出；網路斷線、逾時、5xx 都保留登入，下次再換
  function isRejected(e) { return !!(e && e.status >= 400 && e.status < 500); }

  async function refresh() {
    if (!session || !session.refresh_token) return null;
    if (!refreshing) {
      var used = session.refresh_token;
      refreshing = tokenRequest('refresh_token', { refresh_token: used })
        .then(function (s) { save(s); return s; })
        .catch(function (e) {
          if (!isRejected(e)) return session;
          // 被拒絕時，可能是別的分頁剛換新、舊的 refresh token 已作廢：先看 localStorage 有沒有新的
          var stored = load();
          if (stored && stored.refresh_token && stored.refresh_token !== used) { session = stored; return session; }
          save(null);
          return null;
        })
        .finally(function () { refreshing = null; });
    }
    return refreshing;
  }

  async function ensureFresh() {
    if (!adoptStored()) return null;
    if (session.expires_at - nowS() > REFRESH_MARGIN_S) return session;
    return refresh();
  }

  // 權杖還有效（沒過期）才算登入中；網路斷線時保留的舊權杖不算
  function isValid() { return !!(session && session.expires_at > nowS()); }

  // Email 登入連結回來時，權杖在網址 # 後面；收下後把網址清乾淨
  function consumeRedirect() {
    var hash = location.hash.replace(/^#/, '');
    if (!/access_token=|error=/.test(hash)) return null;
    var p = new URLSearchParams(hash);
    history.replaceState(null, '', location.pathname + location.search);
    if (p.get('error')) return { error: p.get('error_description') || p.get('error') };
    save(fromTokenResponse({
      access_token: p.get('access_token'),
      refresh_token: p.get('refresh_token'),
      expires_at: p.get('expires_at'),
      expires_in: p.get('expires_in'),
    }));
    return null;
  }

  async function fetchRole() {
    var r = await fetch(SB_URL + '/rest/v1/rpc/tada_my_role', {
      method: 'POST',
      headers: headers(),
      body: '{}',
    });
    if (!r.ok) throw new Error('角色查詢失敗（HTTP ' + r.status + '）');
    var role = await r.json();
    return typeof role === 'string' ? role : null;
  }

  function headers(extra) {
    var token = session ? session.access_token : SB_KEY;
    var h = { apikey: SB_KEY, Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' };
    for (var k in (extra || {})) h[k] = extra[k];
    return h;
  }

  /**
   * 寄登入驗證碼到信箱。
   * 本 Supabase 專案與 HiMitsu 共用 Auth，內建信件是「HiMitsu 登入驗證碼」，所以先走
   * edge function tada-login-code，由 service@tada-ai.org.tw 寄出 TADA 版本的信
   * （只寄給 tada_staff 名單內的人）。函式掛掉時才退回內建寄信，確保仍能登入。
   */
  async function sendLoginLink(email) {
    var addr = String(email).trim().toLowerCase();
    var r = null;
    try {
      r = await fetch(SB_URL + '/functions/v1/tada-login-code', {
        method: 'POST',
        headers: { apikey: SB_KEY, 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: addr }),
      });
    } catch (e) { r = null; }
    if (r && r.ok) return;
    if (r && r.status === 429) throw new Error('寄送太頻繁，請等 1 分鐘後再試');
    if (r && r.status === 400) throw new Error('Email 格式不正確');
    return sendBuiltinOtp(addr);
  }

  /** 內建寄信（寄件者是 HiMitsu）。只在 tada-login-code 無法使用時當備援。 */
  async function sendBuiltinOtp(addr) {
    var back = location.origin + location.pathname + location.search;
    var r = await fetch(SB_URL + '/auth/v1/otp?redirect_to=' + encodeURIComponent(back), {
      method: 'POST',
      headers: { apikey: SB_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify({ email: addr, create_user: true }),
    });
    if (r.ok) return;
    var data = await r.json().catch(function () { return {}; });
    var msg = data.msg || data.error_description || data.message || ('HTTP ' + r.status);
    if (r.status === 429 || /rate limit|security purposes/i.test(msg)) throw new Error('寄送太頻繁，請等 1 分鐘後再試');
    throw new Error(msg);
  }

  /** 信裡若是數字驗證碼（範本用 {{ .Token }}），在登入畫面輸入後換成工作階段。 */
  async function verifyLoginCode(email, code) {
    save(await verifyRequest({ type: 'email', email: String(email).trim().toLowerCase(), token: String(code).replace(/\D/g, '') }));
    return session;
  }

  async function verifyRequest(body) {
    var r = await fetch(SB_URL + '/auth/v1/verify', {
      method: 'POST',
      headers: { apikey: SB_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    var data = await r.json().catch(function () { return {}; });
    if (!r.ok) throw new Error(data.msg || data.error_description || data.message || ('HTTP ' + r.status));
    return fromTokenResponse(data);
  }

  async function signInWithPassword(email, password) {
    save(await tokenRequest('password', { email: String(email).trim().toLowerCase(), password: password }));
    return session;
  }

  async function signOut() {
    var s = session;
    save(null);
    if (s) {
      try {
        await fetch(SB_URL + '/auth/v1/logout', {
          method: 'POST', headers: { apikey: SB_KEY, Authorization: 'Bearer ' + s.access_token },
        });
      } catch (e) { /* 伺服器登出失敗不影響本機已清除 */ }
    }
    location.reload();
  }

  // ── 登入畫面（自帶樣式，綠金配色與後台一致）────────────────────────────
  var CSS = [
    '#tada-auth{position:fixed;inset:0;z-index:10000;background:#0d1a0f;display:flex;align-items:center;justify-content:center;padding:16px;font-family:"Noto Sans TC",system-ui,sans-serif}',
    '#tada-auth .box{width:100%;max-width:360px;background:#13261a;border:1px solid #2f4a35;border-radius:14px;padding:28px 24px;color:#e8efe6;display:grid;gap:14px}',
    '#tada-auth h1{margin:0;font-size:20px;color:#d9b75f;letter-spacing:.04em}',
    '#tada-auth p{margin:0;font-size:14px;line-height:1.6;color:#b8c7b5}',
    '#tada-auth button{font:inherit;font-size:15px;border-radius:10px;padding:11px 14px;cursor:pointer;border:1px solid #2f4a35}',
    '#tada-auth .pri{background:#d9b75f;color:#13261a;border-color:#d9b75f;font-weight:600}',
    '#tada-auth .ghost{background:transparent;color:#b8c7b5}',
    '#tada-auth button:focus-visible,#tada-auth input:focus-visible{outline:2px solid #d9b75f;outline-offset:2px}',
    '#tada-auth input{font:inherit;font-size:15px;padding:10px 12px;border-radius:10px;border:1px solid #2f4a35;background:#0d1a0f;color:#e8efe6;width:100%;box-sizing:border-box}',
    '#tada-auth details summary{cursor:pointer;font-size:14px;color:#b8c7b5}',
    '#tada-auth form{display:grid;gap:10px;margin-top:10px}',
    '#tada-auth [hidden]{display:none!important}',
    '#tada-auth .err{color:#f0a07a;font-size:14px;min-height:1em}',
  ].join('');

  function el(tag, attrs, children) {
    var node = document.createElement(tag);
    for (var k in (attrs || {})) {
      if (k === 'text') node.textContent = attrs[k];
      else if (k === 'on') for (var ev in attrs.on) node.addEventListener(ev, attrs.on[ev]);
      else node.setAttribute(k, attrs[k]);
    }
    (children || []).forEach(function (c) { if (c) node.appendChild(c); });
    return node;
  }

  function showWall(opts) {
    var old = document.getElementById('tada-auth');
    if (old) old.remove();
    if (!document.getElementById('tada-auth-css')) {
      document.head.appendChild(el('style', { id: 'tada-auth-css', text: CSS }));
    }
    var err = el('div', { class: 'err', role: 'alert', text: opts.error || '' });
    var box;
    if (opts.denied) {
      box = el('div', { class: 'box' }, [
        el('h1', { text: opts.title }),
        el('p', { text: '此帳號（' + opts.denied + '）尚未開通' + ROLE_LABEL[opts.need] + '權限，請洽協會管理者加入名單。' }),
        err,
        el('button', { class: 'ghost', type: 'button', text: '改用其他帳號登入', on: { click: signOut } }),
      ]);
    } else {
      var email = el('input', { type: 'email', autocomplete: 'username', placeholder: 'Email', required: '' });
      var pw = el('input', { type: 'password', autocomplete: 'current-password', placeholder: '密碼', required: '' });
      var form = el('form', { on: { submit: function (e) {
        e.preventDefault();
        err.textContent = '登入中…';
        signInWithPassword(email.value, pw.value)
          .then(function () { location.reload(); })
          .catch(function (x) {
            err.textContent = /invalid/i.test(x.message) ? 'Email 或密碼不正確' : '登入失敗：' + x.message;
          });
      } } }, [email, pw, el('button', { class: 'pri', type: 'submit', text: '登入' })]);
      var linkEmail = el('input', { type: 'email', autocomplete: 'email', placeholder: '你的 Email（Gmail 也可以）', required: '' });
      var linkBtn = el('button', { class: 'pri', type: 'submit', text: '寄驗證碼到我的信箱' });
      var linkForm = el('form', { on: { submit: function (e) {
        e.preventDefault();
        linkBtn.disabled = true;
        err.textContent = '寄送中…';
        sendLoginLink(linkEmail.value)
          .then(function () {
            err.textContent = '已寄出。請到 ' + linkEmail.value.trim() + ' 收「TADA 會務後台登入驗證碼」，把 8 位數驗證碼輸入下方欄位。沒看到時，請查垃圾郵件匣。沒開通的 Email 不會收到信。';
            codeForm.hidden = false;
            codeInput.focus();
          })
          .catch(function (x) { err.textContent = '寄送失敗：' + x.message; })
          .finally(function () { linkBtn.disabled = false; });
      } } }, [linkEmail, linkBtn]);
      // 不設 maxlength：舊信件的驗證碼數字之間有空格，貼上時會被截斷；改成輸入後只留數字
      var codeInput = el('input', { type: 'text', inputmode: 'numeric', autocomplete: 'one-time-code', placeholder: '信裡的驗證碼', required: '', on: { input: function () {
        var digits = codeInput.value.replace(/\D/g, '').slice(0, 10);
        if (digits !== codeInput.value) codeInput.value = digits;
      } } });
      var codeForm = el('form', { on: { submit: function (e) {
        e.preventDefault();
        err.textContent = '驗證中…';
        verifyLoginCode(linkEmail.value, codeInput.value)
          .then(function () { location.reload(); })
          .catch(function (x) {
            err.textContent = /expired|invalid/i.test(x.message) ? '驗證碼錯誤或已過期，請重新寄送' : '驗證失敗：' + x.message;
          });
      } } }, [codeInput, el('button', { class: 'pri', type: 'submit', text: '用驗證碼登入' })]);
      codeForm.hidden = true;
      box = el('div', { class: 'box' }, [
        el('h1', { text: opts.title }),
        el('p', { text: '請用已開通的帳號登入。輸入 Email，系統會寄一組驗證碼給你，不必設密碼。' }),
        linkForm,
        codeForm,
        err,
        el('details', {}, [el('summary', { text: '現場共用帳號（Email＋密碼）' }), form]),
      ]);
    }
    document.body.appendChild(el('div', { id: 'tada-auth' }, [box]));
  }

  /**
   * 擋在頁面最前面：未登入或角色不足就蓋登入畫面，Promise 不會 resolve。
   * 通過時 resolve { email, role }，並開始背景定時換新權杖。
   */
  async function gate(opts) {
    var need = (opts && opts.need) || 'admin';
    var title = (opts && opts.title) || 'TADA 會務系統';
    var redirectError = consumeRedirect();
    if (!session) session = load();
    if (redirectError) { showWall({ title: title, need: need, error: '登入失敗：' + redirectError.error + '（登入連結只能用一次，且 1 小時內有效）' }); return new Promise(function () {}); }
    if (!(await ensureFresh())) { showWall({ title: title, need: need }); return new Promise(function () {}); }

    var role;
    try { role = await fetchRole(); } catch (e) {
      showWall({ title: title, need: need, error: e.message });
      return new Promise(function () {});
    }
    if (!role || ROLE_RANK[role] < ROLE_RANK[need]) {
      showWall({ title: title, need: need, denied: session.email || '未知帳號' });
      return new Promise(function () {});
    }
    setInterval(ensureFresh, CHECK_EVERY_MS);
    document.addEventListener('visibilitychange', function () { if (!document.hidden) ensureFresh(); });
    window.addEventListener('online', function () { ensureFresh(); });
    window.addEventListener('storage', function (ev) { if (ev.key === STORE_KEY) adoptStored(); });
    return { email: session.email, role: role, label: ROLE_LABEL[role] };
  }

  session = load();

  window.TadaAuth = {
    gate: gate,
    headers: headers,
    token: function () { return session ? session.access_token : null; },
    email: function () { return session ? session.email : null; },
    ensureFresh: ensureFresh,
    isValid: isValid,
    signOut: signOut,
  };
})();
