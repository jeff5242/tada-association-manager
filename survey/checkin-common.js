// 活動報到共用：名單分類與時間格式（結果頁、現場統計、報到管理共用）
// 出席＝正式理監事：理事長、副理事長、常務理事、理事、常務監事、監事（不含候補、榮譽）
// 列席＝名單上其他人：候補理監事、秘書長、副秘書長、列席人員
(function () {
  'use strict';
  var isDirector = function (role) { return /理事/.test(role || '') && !/候補|榮譽/.test(role || ''); };
  var isSupervisor = function (role) { return /監事/.test(role || '') && !/候補|榮譽/.test(role || ''); };
  var isFormal = function (role) { return isDirector(role) || isSupervisor(role); };

  /**
   * 依名單與報到紀錄算出各類人數。
   * @param {{name:string, role:string}[]} roster
   * @param {{name:string, kind:string}[]} checkins
   */
  function summarize(roster, checkins) {
    var done = new Set(checkins.filter(function (c) { return c.kind === 'roster'; }).map(function (c) { return c.name; }));
    var group = function (test) {
      var all = roster.filter(function (r) { return test(r.role); });
      return { total: all.length, in: all.filter(function (r) { return done.has(r.name); }).length };
    };
    return {
      directors: group(isDirector),
      supervisors: group(isSupervisor),
      observers: group(function (role) { return !isFormal(role); }),
      rosterIn: done.size,
      rosterTotal: roster.length,
      guests: checkins.filter(function (c) { return c.kind === 'guest'; }).length,
      total: checkins.length,
      done: done,
    };
  }

  // 理監事會議出席門檻：過半數
  var majority = function (n) { return Math.floor(n / 2) + 1; };

  var fmtTime = function (t) {
    return new Date(t).toLocaleString('zh-TW', { timeZone: 'Asia/Taipei', month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hour12: false });
  };
  var fmtClock = function (t) {
    return new Date(t).toLocaleTimeString('zh-TW', { timeZone: 'Asia/Taipei', hour: '2-digit', minute: '2-digit', hour12: false });
  };
  // datetime-local（台灣時間）↔ ISO
  var toLocalInput = function (t) {
    var d = new Date(new Date(t).getTime() + 8 * 3600 * 1000);
    return d.toISOString().slice(0, 16);
  };
  var fromLocalInput = function (v) { return v ? v + ':00+08:00' : null; };

  window.TadaCheckin = {
    isDirector: isDirector, isSupervisor: isSupervisor, isFormal: isFormal,
    summarize: summarize, majority: majority,
    fmtTime: fmtTime, fmtClock: fmtClock, toLocalInput: toLocalInput, fromLocalInput: fromLocalInput,
  };
})();
