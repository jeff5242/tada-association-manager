/* 報到頁共用的告知文字（2026-12-24 方乃正確認：草稿一、草稿二修訂版）
 * - 報到拍照告知：iPad 報到台
 * - 牛奶股份有限公司 合作意向（選填）：LINE 報到頁與 iPad 報到台
 * 改合作意向文字時，必須同時改 supabase/tada_event_checkin.sql 的 tada_partner_intent_version 版本號。
 */
(function () {
  var PHOTO_SHORT = '📷 報到時會拍一張照片，作為本次會議的出席紀錄。照片只供本會秘書處核對出席，會議結束後 30 天內刪除。不想拍照，請告訴工作人員，改用人工核對，不影響報到。';
  var PHOTO_FULL_TITLE = '台灣科技農企業發展協會　報到拍照個人資料告知事項';
  var PHOTO_FULL = [
    '依個人資料保護法第 8 條，本會在您報到時拍攝照片前，告知下列事項：',
    '一、蒐集者：台灣科技農企業發展協會（以下簡稱本會）。',
    '二、蒐集目的：會議出席紀錄與出席者身分核對（法人或團體對會員、理事、監事及其他成員名冊之內部管理）。',
    '三、蒐集的資料：報到時拍攝的照片、姓名、報到時間。',
    '四、利用期間：自拍攝時起，至會議結束後 30 日止。期滿後刪除。',
    '五、利用地區：臺灣，以及本會使用的雲端服務主機所在地（日本）。',
    '六、利用對象：本會秘書處工作人員。本會不會將照片提供給第三人，也不會公開。',
    '七、利用方式：核對出席名單與出席人數，處理出席紀錄的疑義。',
    '八、您的權利：您可以依個人資料保護法第 3 條，向本會請求查詢、閱覽、製給複本、補充或更正、停止蒐集處理利用，或刪除您的照片。請寄信到 service@tada-ai.org.tw。',
    '九、不提供的影響：您可以拒絕拍照。拒絕時，工作人員改用人工核對您的身分，不影響您報到與出席。'
  ];

  var INTENT_LABEL = '（選填）我有興趣了解牛奶股份有限公司的非侵入式工廠設備，同意本會將我的姓名、單位與聯絡方式提供給牛奶公司，方便日後聯繫。';
  var INTENT_NOTE = '不勾選也可以完成報到。';
  var INTENT_TITLE = '合作意向說明';
  var INTENT_FULL = [
    '勾選這個選項，表示您有興趣進一步了解牛奶股份有限公司（統一編號 53535550）的非侵入式工廠設備，日後有機會時，雙方可以洽談合作。',
    '這只是意向表達，不是合約。勾選後，您沒有購買、試用或簽約的義務。日後如果真的合作，雙方再另外討論與簽約。',
    '您同意台灣科技農企業發展協會將您的姓名、單位、職稱與聯絡方式提供給牛奶公司。牛奶公司只用這些資料和您聯繫、介紹產品，不提供給其他人。',
    '您可以隨時寄信到 jeff@milkidea.com 取消這個意向。取消後，牛奶公司不再和您聯繫，並刪除您的聯絡資料。'
  ];

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  // 可展開的完整說明：<details><summary>說明</summary>…</details>
  function details(summary, title, paras) {
    var d = el('details', 'notice-more');
    d.appendChild(el('summary', null, summary));
    d.appendChild(el('div', 'notice-title', title));
    paras.forEach(function (p) { d.appendChild(el('p', null, p)); });
    return d;
  }

  // 把拍照告知放進容器：短版一段＋「完整說明」
  function renderPhoto(box) {
    box.replaceChildren(el('div', 'notice-short', PHOTO_SHORT), details('完整說明', PHOTO_FULL_TITLE, PHOTO_FULL));
  }

  // 把合作意向勾選框放進容器；回傳 checkbox 元素（預設不勾）
  function renderIntent(box, id) {
    var label = el('label', 'intent-row');
    var cb = el('input'); cb.type = 'checkbox'; cb.id = id; cb.checked = false;
    label.append(cb, el('span', null, INTENT_LABEL));
    box.replaceChildren(label, el('div', 'intent-note', INTENT_NOTE), details('說明', INTENT_TITLE, INTENT_FULL));
    return cb;
  }

  window.TadaNotices = { renderPhoto: renderPhoto, renderIntent: renderIntent, PHOTO_SHORT: PHOTO_SHORT, INTENT_LABEL: INTENT_LABEL };
})();
