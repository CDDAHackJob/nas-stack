// NAS status GUI: one static bundle, served by nas-web on the box and by
// the device helper elsewhere. Both serve the same three endpoints:
//   GET  /api/snapshot        {export, last_action, panel (base64 PNG),
//                             served_at (NAS epoch; absent if unknown)}
//   GET  /api/live            {record, age}: the panel's live record, or
//                             503 {state: connecting | busy | no data}
//   POST /api/press/<button>  {reply: queued | busy | error}
// Every exported value is inserted as text (textContent), never as HTML.
// Button greying and the refusal preview are usability only: the handler's
// guards on the NAS decide every press.
'use strict';
(function () {
  var TOKEN_KEY = 'nas-token';
  if (location.hash.indexOf('#token=') === 0) {
    sessionStorage.setItem(TOKEN_KEY, decodeURIComponent(location.hash.slice(7)));
    history.replaceState(null, '', location.pathname);
  }
  var token = sessionStorage.getItem(TOKEN_KEY) || '';

  var TABS = [['panel', 'Panel'], ['drives', 'Drives'], ['network', 'Network'],
    ['backups', 'Backups'], ['maintenance', 'Maintenance'], ['pool', 'Pool'],
    ['events', 'Events'], ['power', 'Power'], ['health', 'Box health']];
  var TAB_SOURCES = {
    panel: ['panel'], drives: ['drives_poll', 'smart_state'], network: ['poll', 'wg'],
    backups: ['snapshots', 'backup'], maintenance: ['maint', 'scan'],
    pool: ['zpool_list', 'zpool_status', 'zfs_list'], events: ['events'],
    power: ['ups', 'ups_gate'], health: ['doctor']
  };
  var COMMANDS = {
    'scrub-queue': 'nas-maint run scrub', 'short-queue': 'nas-maint run short',
    'scrub-now': 'nas-maint run scrub --force', 'short-now': 'nas-maint run short --force',
    'backup-now': 'nas-backup run --force'
  };
  var LABELS = {
    'scrub-queue': 'Queue scrub', 'short-queue': 'Queue short test',
    'scrub-now': 'Scrub now', 'short-now': 'Short test now', 'backup-now': 'Backup now'
  };
  var REASONS = {
    counter: 'one accepted press per 24 h', night: 'refused 00:00 to 06:00',
    'now-window': 'only 06:00 to 18:00', 'thu-fri': 'refused Thursday 12:00 to Friday 06:00',
    'queue-night': 'the next 03:00 window is not Tuesday, Wednesday or Thursday',
    'backup-window': 'only Monday 06:00 to midnight', ntp: 'clock not NTP-synchronized',
    'in-progress': 'maintenance, a drive swap or a backup is running',
    'unit-failed': 'a maintenance or backup unit is in the failed state',
    scan: 'pool scan in progress or maintenance blocked', suspended: 'suspended or skipped',
    'maint-suspended': 'a maintenance task is suspended', owed: 'work is already owed tonight',
    pool: 'pool not ONLINE', 'scrub-recent': 'last scrub under 7 days ago (or unreadable)',
    'scrub-duration': 'last scrub took 4 h or more', 'backup-recent': 'newest capture under 7 days old (or unreadable)'
  };

  var S = {
    tab: 'panel', snap: null, fetchedAt: 0, fetching: false, lastOk: null, manualAt: 0,
    open: {}, reasonOpen: null, press: null, filter: { 1: true, 2: true, 3: true }, panelUrl: null,
    view: 'live', live: null, liveState: null, liveFetching: false
  };

  // ------------------------------------------------------------- helpers
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = String(text);
    return e;
  }
  function add(parent) {
    for (var i = 1; i < arguments.length; i++) if (arguments[i]) parent.appendChild(arguments[i]);
    return parent;
  }
  function pad(n) { return (n < 10 ? '0' : '') + n; }
  function when(t) {
    if (t === undefined || t === null) return '-';
    var d = new Date(t * 1000);
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' +
      pad(d.getHours()) + ':' + pad(d.getMinutes());
  }
  function bytes(n) {
    if (n === undefined || n === null) return '-';
    var u = ['B', 'K', 'M', 'G', 'T', 'P'], i = 0;
    while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
    return (i ? n.toFixed(n < 10 ? 2 : 1) : String(n)) + u[i];
  }
  function val(v, suffix) { return v === undefined || v === null ? '-' : String(v) + (suffix || ''); }
  // NAS time now, estimated without comparing clocks across machines:
  // the server's served_at (the NAS clock when it answered) plus the time
  // since the fetch. Without served_at, the export's own written time.
  function nasNow() {
    var snap = S.snap, ex = snap && snap.export;
    var base = snap && typeof snap.served_at === 'number' ? snap.served_at : ex && ex.written;
    if (!base) return null;
    return base + (Date.now() - S.fetchedAt) / 1000;
  }
  // Seconds export.json was old when served, or null when unknown.
  function exportAge() {
    var snap = S.snap, ex = snap && snap.export;
    if (!ex || !ex.written || typeof snap.served_at !== 'number') return null;
    return snap.served_at - ex.written;
  }
  function ex() { return (S.snap && S.snap.export) || {}; }
  function toggleKey(key) {
    S.open[key] = !S.open[key];
    render();
  }
  function unavailable(box, names) {
    var src = ex().sources || {};
    names.forEach(function (n) {
      if (src[n] && src[n].ok === false) {
        add(box, el('div', 'unavail', n + ': unavailable since ' +
          (src[n].since ? when(src[n].since) : 'never read')));
      }
    });
  }
  function asOf(box, sec) {
    var n = nasNow();
    if (!sec || !sec.as_of) return;
    var old = n !== null && n - sec.as_of > 3600;
    add(box, el('div', old ? 'stale' : '', 'as of ' + when(sec.as_of) + (old ? ' (over 1 h old)' : '')));
  }

  // ------------------------------------------------------------- fetch
  function headers() { return { 'X-Nas-Token': token }; }
  function fetchSnap(manual) {
    var now = Date.now();
    if (S.fetching) return;
    if (manual && now - S.manualAt < 10000) return;
    if (manual) S.manualAt = now;
    S.fetching = true;
    fetch('/api/snapshot', { headers: headers(), cache: 'no-store' }).then(function (r) {
      if (!r.ok) throw new Error('HTTP ' + r.status);
      return r.json();
    }).then(function (snap) {
      S.snap = snap;
      S.fetchedAt = Date.now();
      S.lastOk = true;
      if (S.panelUrl) URL.revokeObjectURL(S.panelUrl);
      S.panelUrl = null;
      if (snap.panel) {
        var bin = atob(snap.panel), buf = new Uint8Array(bin.length);
        for (var i = 0; i < bin.length; i++) buf[i] = bin.charCodeAt(i);
        S.panelUrl = URL.createObjectURL(new Blob([buf], { type: 'image/png' }));
      }
      // An old export means the NAS was idle: this request woke the
      // export, so fetch again once it has had time to run.
      var age = exportAge();
      if (age !== null && age > 120 && !S.refetched) {
        S.refetched = true;
        setTimeout(function () { fetchSnap(false); }, 5000);
      } else if (age !== null && age <= 120) {
        S.refetched = false;
      }
      checkPress();
    }).catch(function () {
      S.lastOk = false;
    }).then(function () {
      S.fetching = false;
      S.manualAt = Date.now();      // manual refresh waits 10 s after any fetch
      render();
    });
  }

  // ------------------------------------------------------------- buttons
  function lastActionKey() { return JSON.stringify((S.snap && S.snap.last_action) || null); }
  function pressGreyed() { return S.press !== null; }
  function checkPress() {
    if (!S.press) return;
    if (lastActionKey() !== S.press.la || Date.now() - S.press.at > 120000) S.press = null;
  }
  function button(name) {
    var pv = (ex().buttons || {}).preview || {};
    var code = pv[name];
    var greyed = pressGreyed() || code !== 'allowed';
    var b = el('button', 'btn', LABELS[name]);
    b.setAttribute('aria-disabled', greyed ? 'true' : 'false');
    b.addEventListener('click', function (ev) {
      ev.stopPropagation();
      if (greyed) {
        S.reasonOpen = S.reasonOpen === name ? null : name;
        render();
        return;
      }
      confirmPress(name);
    });
    var wrap = el('span');
    add(wrap, b);
    return { node: wrap, reason: S.reasonOpen === name ?
      el('div', 'reason', LABELS[name] + ': ' + (pressGreyed() ? 'waiting for the last press' :
        code ? (REASONS[code] || code) : 'no preview yet')) : null };
  }
  function buttonRow(box, names, cls) {
    var row = el('div', 'buttons' + (cls ? ' ' + cls : ''));
    var reasons = [];
    names.forEach(function (n) {
      var b = button(n);
      add(row, b.node);
      if (b.reason) reasons.push(b.reason);
    });
    reasons.forEach(function (r) { add(row, r); });
    var np = (ex().buttons || {}).next_press;
    var n = nasNow();
    if (np && n !== null && np > n) add(row, el('div', 'reason', 'next press possible after ' + when(np)));
    add(box, row);
  }
  function confirmPress(name) {
    var ov = document.getElementById('overlay');
    ov.replaceChildren();
    var d = el('div', 'dialog');
    add(d, el('div', '', name + ': send?'), el('div', 'cmd', COMMANDS[name]));
    var row = el('div', 'buttons');
    var cancel = el('button', 'btn', 'Cancel'), send = el('button', 'btn', 'Send');
    cancel.addEventListener('click', closeOverlay);
    send.addEventListener('click', function () { closeOverlay(); sendPress(name); });
    add(row, cancel, send);
    add(d, row);
    d.addEventListener('click', function (e) { e.stopPropagation(); });
    add(ov, d);
    ov.hidden = false;
  }
  function closeOverlay() {
    var ov = document.getElementById('overlay');
    ov.hidden = true;
    ov.replaceChildren();
  }
  function sendPress(name) {
    S.press = { at: Date.now(), la: lastActionKey() };
    render();
    fetch('/api/press/' + name, { method: 'POST', headers: headers() }).then(function (r) {
      return r.ok ? r.json() : { reply: 'error' };
    }).catch(function () { return { reply: 'error' }; }).then(function (j) {
      if (j.reply !== 'queued') S.press = null;
      S.pressReply = name + ': ' + j.reply;
      render();
    });
  }

  // ------------------------------------------------------------- live panel
  // The Panel tab's Live view draws the panel from poll.lua's live record
  // (GET /api/live every 2 s while shown): same elements, order and colours
  // by zone as nas-panel.conf; close, not pixel-exact. Positions were
  // measured off the panel's own framebuffer, not derived from the conf's
  // goto values. Text is placed by its cap top: with line-height 1 the
  // bundled font's caps start CAP em below the line box's top.
  var CAP = 0.105;
  // Points to CSS pixels. The panel's X server runs at 100 DPI, but Xft's
  // hinting snaps sizes 8-24 to what 96 DPI gives here: measured against
  // the panel's framebuffer, every line at those sizes lands within 1 px.
  // Size 48 is the exception (see the pool-state word below).
  var PX_PER_PT = 4 / 3;
  var COL = {
    c1: '#00FFFF', c2: '#00FF00', c3: '#FFF200', c4: '#FF7F27', c5: '#FF000A',
    c6: '#B44FFF', c7: '#999999', c8: '#4C8CFF', def: '#FFF200', green: '#00FF00',
    yellow: '#FFFF00', black: '#000000'
  };
  // Zone-to-colour ladders, as the conf's ${if_match} chains pick them
  // (GUI_TESTS parses the conf and compares every element against these).
  var LADDERS = {
    bar: { '-1': COL.c7, 0: COL.def, 1: COL.c4, 2: COL.c5, 3: COL.c6 },
    state: { '-1': COL.c7, 0: COL.c2, 1: COL.c3, 2: COL.c4, 3: COL.c5 },
    conn: { 0: COL.c5, 1: COL.c2, 2: COL.c4, 3: COL.c8, 4: COL.c3, 5: COL.c1, 6: COL.c6 }
  };
  function ladderOf(key) {
    if (/^zone |^zpool_zone$/.test(key)) return 'bar';
    if (/^conn_cat /.test(key)) return 'conn';
    return 'state';
  }
  function zoneValue(lad, v) {
    var n = Number(v);
    if (lad === 'conn') return (n >= 1 && n <= 6) ? n : 0;
    if (!(n >= -1)) return -1;   // a missing zone reads as stale, as in the conf
    return n > 3 ? 3 : Math.floor(n);
  }
  function colourFor(key, v) {
    var lad = ladderOf(key);
    return LADDERS[lad][zoneValue(lad, v)];
  }
  window.NASLIVE = { colour: colourFor };

  function liveAge() {
    return S.live ? S.live.age + (Date.now() - S.live.at) / 1000 : null;
  }
  function fetchLive() {
    if (S.liveFetching) return;
    S.liveFetching = true;
    var status = 0;
    fetch('/api/live', { headers: headers(), cache: 'no-store' }).then(function (r) {
      status = r.status;
      return r.json();
    }).then(function (j) {
      if (status === 200 && j && j.record) {
        S.live = { rec: j.record, age: Number(j.age) || 0, at: Date.now() };
        S.liveState = null;
      } else {
        S.liveState = (j && j.state) || 'cannot reach the NAS';
      }
    }).catch(function () {
      S.liveState = 'cannot reach the NAS';
    }).then(function () {
      S.liveFetching = false;
      if (S.tab === 'panel' && S.view === 'live') render();
    });
  }
  function liveShown() {
    return S.tab === 'panel' && S.view === 'live' && document.visibilityState === 'visible';
  }

  function drawLive(box) {
    var root = el('div', 'live');
    add(box, root);
    var rec = S.live && S.live.rec;
    var age = liveAge();
    if (!rec || age > 10 || S.liveState) root.classList.add('stale');
    if (!rec || S.liveState) {
      var word = S.liveState === 'no data' ? 'no live data' : (S.liveState || 'connecting');
      add(root, el('div', 'msg', word));
      if (!rec) return;
    }
    var L = rec.lua || {}, C0 = rec.conky || {}, R = rec.rings || {}, C = {};
    ['cpu', 'mem', 'memmax', 'memperc', 'swap', 'swapmax', 'swapperc', 'downspeed', 'upspeed',
      'time_hm', 'time_month', 'time_day', 'time_year'].forEach(function (k) {
      C[k] = C0[k] === undefined || C0[k] === null ? '' : String(C0[k]);
    });
    function g(name, a, i) {
      var v = L[name];
      if (a !== undefined) v = v && typeof v === 'object' ? v[a] : undefined;
      if (i !== undefined) v = Array.isArray(v) ? v[i - 1] : undefined;
      return v === undefined || v === null ? '' : v;
    }
    // A line of spans [text, colour, pt, bold] from (x, cap top). Points
    // to pixels at PX_PER_PT.
    function line(x, cap, pt, bold, spans) {
      var d = el('div', 't');
      d.style.left = x + 'px';
      d.style.top = (cap - pt * PX_PER_PT * CAP) + 'px';
      d.style.fontSize = (pt * PX_PER_PT) + 'px';
      d.style.fontWeight = bold ? '700' : '400';
      spans.forEach(function (s) {
        var sp = el('span', '', s[0]);
        sp.style.color = s[1];
        if (s[2]) sp.style.fontSize = (s[2] * PX_PER_PT) + 'px';
        if (s[3] !== undefined) sp.style.fontWeight = s[3] ? '700' : '400';
        add(d, sp);
      });
      add(root, d);
      return d;
    }
    function bar(x, y, w, h, value, colour) {
      var b = el('div', 'b');
      b.style.left = x + 'px'; b.style.top = y + 'px';
      b.style.width = w + 'px'; b.style.height = h + 'px';
      b.style.borderColor = colour;
      var f = el('i');
      var v = Math.max(0, Math.min(100, Number(value) || 0));
      f.style.width = v + '%';
      f.style.background = colour;
      add(b, f);
      add(root, b);
    }
    function graph(x, y, w, h, ring, lo, hi, scale100, border) {
      var c = el('canvas');
      c.width = w; c.height = h;
      c.style.left = x + 'px'; c.style.top = y + 'px';
      var ctx = c.getContext('2d');
      ctx.strokeStyle = border;
      ctx.strokeRect(0.5, 0.5, w - 1, h - 1);
      var vals = Array.isArray(ring) ? ring : [];
      var max = scale100 ? 100 : Math.max.apply(null, [1].concat(vals));
      var a = hex(lo), b = hex(hi), inner = h - 2;
      // Newest column on the right; each column coloured by its own value
      // between the graph's low and high colours (conky's -t).
      for (var k = 0; k < vals.length && k < w - 2; k++) {
        var v = Math.max(0, Math.min(max, Number(vals[vals.length - 1 - k]) || 0));
        var t = v / max, hh = Math.round(t * inner);
        if (!hh) continue;
        ctx.fillStyle = 'rgb(' + Math.round(a[0] + (b[0] - a[0]) * t) + ',' +
          Math.round(a[1] + (b[1] - a[1]) * t) + ',' + Math.round(a[2] + (b[2] - a[2]) * t) + ')';
        ctx.fillRect(w - 2 - k, h - 1 - hh, 1, hh);
      }
      add(root, c);
    }

    // Pool state word and its sub-line.
    var ps = colourFor('pool_state_zone', g('pool_state_zone'));
    // Size 48 on the panel is 3.3% larger than 48 at PX_PER_PT (measured:
    // ONLINE 189 x 50 px of ink there, 183 x 48 here), so it gets 49.6.
    line(2, 7, 49.6, false, [[g('pool_state'), ps]]);
    // Size 24: same height as the panel's, but Xft advances 17 px a
    // character there and 16 here (measured), hence 1 px letter spacing.
    line(2, 63, 24, false, [[g('pool_state_sub'), ps]]).style.letterSpacing = '1px';
    // Filesystems.
    [['BOOT', 'fsboot'], ['ROOT', 'fsroot'], ['HOME', 'fshome'], ['VIRT', 'fsvirt']].forEach(function (f, i) {
      line(2, 94 + 16 * i, 10, false, [[f[0], COL.def]]);
      line(36, 94 + 16 * i, 10, false, [[g('fs_pctf', f[1]), COL.def]]);
      bar(80, 92 + 16 * i, 90, 11, g('fs_pct', f[1]), colourFor('zone ' + f[1], g('zone', f[1])));
    });
    line(216, 92, 12, true, [['Events:' + g('events_text'), colourFor('events_zone', g('events_zone'))]]);
    line(175, 110, 10, false, [[C.time_hm + ' ' + C.time_month + '/' + C.time_day + '/' + C.time_year,
      COL.def]]);
    line(175, 125, 10, false, [['Swap:' + C.swapperc + '% ' + C.swap + '/' + C.swapmax, COL.def]]);
    bar(179, 140, 157, 11, C.swapperc, COL.def);
    line(2, 160, 12, true, [['RAM:', COL.green], [C.memperc + '%', COL.yellow],
      [' ' + C.mem + '/' + C.memmax, COL.yellow, 10, false]]);
    line(179, 163, 12, true, [['CPU Graph: ', COL.green], [C.cpu + '%', COL.yellow]]);
    graph(2, 179, 157, 53, R.mem, '#00FF00', '#FF000A', true, COL.yellow);
    graph(179, 179, 157, 53, R.cpu, '#00FF00', '#FF000A', true, COL.yellow);
    line(2, 235, 12, false, [['Dnload: ', COL.green], [C.downspeed, COL.yellow]]);
    line(179, 235, 12, false, [['Upload: ', COL.green], [C.upspeed, COL.yellow]]);
    graph(2, 253, 157, 53, R.down, '#00FF00', '#FF000A', false, COL.yellow);
    graph(179, 253, 157, 53, R.up, '#00FF00', '#FF000A', false, COL.yellow);
    line(3, 315, 22, true, [[g('maint_next_label'), COL.green], [' ' + g('maint_next_body'), COL.def]]);
    // CPU usage and core temperatures, 12 rows each.
    for (var i = 1; i <= 12; i++) {
      var y = 3 + 15 * (i - 1);
      var lab = i === 1 ? null : 'CORE ' + (i < 10 ? ' ' : '') + i;
      line(i === 1 ? 345 : 346, y + (i === 1 ? 3 : 2), 8, i === 1, [[i === 1 ? 'CPU USE' : lab, i === 1 ? COL.green : COL.def]]);
      bar(391, y, 105, 11, g('usage', String(i)), colourFor('zone usage' + i, g('zone', 'usage' + i)));
      line(393, y + 2, 8, false, [[g('usage_text', String(i)), COL.black]]);
      line(i === 1 ? 500 : 501, y + (i === 1 ? 2 : 1), 8, i === 1, [[i === 1 ? 'CPUTEMP' : lab, i === 1 ? COL.green : COL.def]]);
      bar(546, y - 1, 105, 11, g('temp', 'cpu' + i), colourFor('zone cpu' + i, g('zone', 'cpu' + i)));
      line(548, y + 1, 8, false, [[g('temp_text', 'cpu' + i), COL.black]]);
    }
    // Vault drive temperatures.
    line(658, 3, 12, true, [['Vault Drive Temps', COL.green]]);
    ['hdd1', 'hdd2', 'hdd3', 'hdd4', 'hdd5', 'hdd6', 'hdd7', 'hdd8', 'nvm1', 'nvm2'].forEach(function (k, j) {
      var y = 22 + 16 * j;
      var name = k[0] === 'h' ? 'HDD  ' + k.slice(3) : 'NVME ' + k.slice(3);
      line(656, y + 2, 8, false, [[name, COL.def]]);
      bar(694, y, 105, 12, g('temp', k), colourFor('zone ' + k, g('zone', k)));
      line(696, y + 2, 8, false, [[g('temp_text', k), COL.black]]);
    });
    // Maintenance counters, pool bar, datasets, pool graphs.
    line(372, 184, 12, false, [['Last Scrub: ', COL.green],
      [g('maint_scrub'), colourFor('maint_scrub_zone', g('maint_scrub_zone'))], [' ', COL.def],
      [' Last DskChk: ', COL.green], [g('maint_dskchk'), colourFor('maint_dskchk_zone', g('maint_dskchk_zone'))],
      [' ', COL.def], [' Last Bckup: ', COL.green],
      [g('backup_last'), colourFor('backup_last_zone', g('backup_last_zone'))]]);
    bar(372, 204, 418, 32, g('zpool_bar'), colourFor('zpool_zone', g('zpool_zone')));
    line(440, 215, 12, false, [['Total Pool Usage: ' + g('zpool', 'capacity') + '  ' + g('zpool', 'alloc') +
      ' / ' + g('zpool', 'size'), COL.green]]);
    var ds = [];
    [['PUB', ''], ['GAM', ''], ['USR', ' '], ['OSR', ' ']].forEach(function (d, j) {
      ds.push([(j ? '  ' : '') + d[0] + ' ', COL.green]);
      ds.push([g('ds_pct', d[0]), colourFor('ds_zone ' + d[0], g('ds_zone', d[0]))]);
      ds.push([d[1] + g('ds_alloc', d[0]), COL.def]);
    });
    line(341, 247, 12, false, ds);
    graph(372, 266, 204, 43, R.pool_read, '#008024', '#00FF00', false, COL.def);
    graph(584, 266, 204, 43, R.pool_write, '#804014', '#FF7F27', false, COL.def);
    line(435, 283, 12, false, [['Read ' + g('pool_read_rate'), COL.def]]);
    line(643, 283, 12, false, [['Write ' + g('pool_write_rate'), COL.def]]);
    // Connections.
    [['in', 372, 'INBOUND '], ['out', 584, 'OUTBOUND ']].forEach(function (d) {
      line(d[1], 317, 9, true, [[d[2] + g('conn_count', d[0]), COL.green]]);
      for (var r = 1; r <= 11; r++) {
        line(d[1], 331 + 11.95 * (r - 1), 8, false,
          [[g('conn_line', d[0], r), colourFor('conn_cat ' + d[0] + ' ' + r, g('conn_cat', d[0], r))]]);
      }
      line(d[1], 331 + 11.95 * 11, 8, false, [[g('conn_more', d[0]), COL.def]]);
    });
    // Fan and drive icons, drawn as poll.lua's draw hook paints them.
    add(root, fanSvg(LADDERS.state[zoneValue('state', rec.fan)]));
    add(root, drivesSvg(Array.isArray(rec.drives) ? rec.drives : []));
  }

  function hex(h) {
    return [parseInt(h.slice(1, 3), 16), parseInt(h.slice(3, 5), 16), parseInt(h.slice(5, 7), 16)];
  }
  var SVGNS = 'http://www.w3.org/2000/svg';
  function svgEl(tag, attrs) {
    var e = document.createElementNS(SVGNS, tag);
    Object.keys(attrs).forEach(function (k) { e.setAttribute(k, attrs[k]); });
    return e;
  }
  function svgBox(x, y, w, h) {
    var s = svgEl('svg', { width: w, height: h, viewBox: x + ' ' + y + ' ' + w + ' ' + h });
    s.style.left = x + 'px'; s.style.top = y + 'px';
    return s;
  }
  function f2(n) { return n.toFixed(2); }
  // On the panel, poll.lua's draw hook paints 3 px up and left of its own
  // constants (measured off the framebuffer: fan and drive icons alike).
  var HOOK = -3;
  // poll.lua fan_draw: 5 swept blades and a hub, at (5, 360), 120 px.
  function fanSvg(colour) {
    var X = 5 + HOOK, Y = 360 + HOOK, SIZE = 120;
    var F = { blades: 5, sweep: 0.85, hmax: 0.40, taper: 0.0, ri: 0.20, ro: 0.97, hub: 0.22, curve: 1.6, steps: 40 };
    var s = svgBox(X, Y, SIZE, SIZE);
    var c = SIZE / 2, R = SIZE / 2 - 0.5, r0 = R * F.ri, r1 = R * F.ro, cx = X + c, cy = Y + c, n = F.steps;
    for (var b = 0; b < F.blades; b++) {
      var a0 = b * 2 * Math.PI / F.blades;
      var ang = function (t) { return a0 + F.sweep * Math.pow(t, F.curve); };
      var half = function (t) { return F.hmax * (0.55 + 0.45 * Math.sin(Math.PI * t)) * (1.0 - F.taper * t); };
      var d = '', k, t, r, a;
      for (k = 0; k <= n; k++) {
        t = k / n; r = r0 + (r1 - r0) * t; a = ang(t) + half(t);
        d += (k ? 'L' : 'M') + f2(cx + r * Math.cos(a)) + ' ' + f2(cy + r * Math.sin(a));
      }
      a = ang(1) - half(1);
      d += 'A' + f2(r1) + ' ' + f2(r1) + ' 0 0 0 ' + f2(cx + r1 * Math.cos(a)) + ' ' + f2(cy + r1 * Math.sin(a));
      for (k = n; k >= 0; k--) {
        t = k / n; r = r0 + (r1 - r0) * t; a = ang(t) - half(t);
        d += 'L' + f2(cx + r * Math.cos(a)) + ' ' + f2(cy + r * Math.sin(a));
      }
      add(s, svgEl('path', { d: d + 'Z', fill: colour }));
    }
    add(s, svgEl('circle', { cx: cx, cy: cy, r: f2(R * F.hub), fill: colour }));
    return s;
  }
  // poll.lua drives_draw: 4 x 2 icons from (130, 348), pitch 59 x 65,
  // icon 50 px, bold label 11 px one pixel below each icon.
  function drivesSvg(drives) {
    var X = 130 + HOOK, Y = 348 + HOOK, PX = 59, PY = 65, S0 = 50, LS = 11;
    var s = svgBox(X, Y, 4 * PX, 2 * PY);
    for (var i = 0; i < 8; i++) {
      var dv = drives[i] || {};
      var colour = LADDERS.state[zoneValue('state', dv.zone)];
      var cx = X + (i % 4) * PX + PX / 2, iy = Y + Math.floor(i / 4) * PY, x = cx - S0 / 2;
      var ccx = x + S0 / 2, ccy = iy + S0 / 2;
      var px = x + S0 * 0.88, py = iy + S0 * 0.14, tx = ccx + S0 * 0.06, ty = ccy + S0 * 0.04;
      var ro = S0 * 0.44, ri = S0 * 0.12;
      add(s, svgEl('path', { 'fill-rule': 'evenodd', fill: colour,
        d: 'M' + f2(ccx + ro) + ' ' + f2(ccy) + 'A' + ro + ' ' + ro + ' 0 1 1 ' + f2(ccx - ro) + ' ' + f2(ccy) +
          'A' + ro + ' ' + ro + ' 0 1 1 ' + f2(ccx + ro) + ' ' + f2(ccy) + 'Z' +
          'M' + f2(ccx + ri) + ' ' + f2(ccy) + 'A' + ri + ' ' + ri + ' 0 1 0 ' + f2(ccx - ri) + ' ' + f2(ccy) +
          'A' + ri + ' ' + ri + ' 0 1 0 ' + f2(ccx + ri) + ' ' + f2(ccy) + 'Z' }));
      add(s, svgEl('circle', { cx: ccx, cy: ccy, r: f2(S0 * 0.30), fill: 'none', stroke: '#000', 'stroke-width': f2(S0 * 0.055) }));
      add(s, svgEl('line', { x1: f2(px), y1: f2(py), x2: f2(tx), y2: f2(ty), stroke: '#000', 'stroke-width': f2(S0 * 0.13) }));
      add(s, svgEl('circle', { cx: f2(px), cy: f2(py), r: f2(S0 * 0.115), fill: '#000' }));
      add(s, svgEl('line', { x1: f2(px), y1: f2(py), x2: f2(tx), y2: f2(ty), stroke: colour, 'stroke-width': f2(S0 * 0.07) }));
      add(s, svgEl('circle', { cx: f2(px), cy: f2(py), r: f2(S0 * 0.075), fill: colour }));
      var label = svgEl('text', { x: f2(cx), y: iy + S0 + 1 + LS, fill: colour, 'text-anchor': 'middle',
        'font-size': LS, 'font-weight': '700', 'font-family': '"Iosevka NAS", monospace' });
      label.textContent = String(dv.label === undefined ? '' : dv.label);
      add(s, label);
    }
    return s;
  }

  // ------------------------------------------------------------- tabs
  var VIEWS = {};
  VIEWS.panel = function (box) {
    box.className = 'panel';
    if (S.view === 'live') { drawLive(box); return; }
    // render() skips the source notes for this tab; the image view needs
    // its own, or a failed capture leaves an old image looking current.
    unavailable(box, ['panel']);
    if (!S.panelUrl) { add(box, el('div', 'unavail', 'panel image unavailable')); return; }
    var img = el('img');
    img.src = S.panelUrl;
    img.alt = 'status panel';
    img.addEventListener('click', function (e) {
      e.stopPropagation();
      if (!window.matchMedia('(pointer: coarse)').matches) return;
      var ov = document.getElementById('overlay');
      ov.replaceChildren();
      var f = el('div', 'full'), big = el('img');
      big.src = S.panelUrl;
      add(f, big);
      add(ov, f);
      ov.hidden = false;
    });
    add(box, img);
  };
  VIEWS.drives = function (box) {
    var d = ex().drives || {};
    asOf(box, d);
    (d.rows || []).forEach(function (r) {
      var key = 'drive:' + r.bay;
      var row = el('div', 'row');
      if (r.empty) {
        add(row, el('span', 'w1', r.bay), el('span', 'grow stale', 'empty'));
        add(box, row);
        return;
      }
      add(row, el('span', 'w1', r.bay), el('span', 'w4', r.model + ' ' + (r.serial || '')),
        el('span', 'w2', val(r.temp, ' C') + ' (high ' + val(r.alltime, ' C') + ')'),
        el('span', 'w5', val(r.poh, ' h')),
        el('span', 'grow ' + (r.last_test && r.last_test.indexOf('Completed without error') === 0 ? 'good' : 'warn'),
          r.last_test || '-'));
      row.addEventListener('click', function (e) { e.stopPropagation(); toggleKey(key); });
      add(box, row);
      if (S.open[key]) {
        var det = el('div', 'detail');
        det.addEventListener('click', function (e) { e.stopPropagation(); });
        add(det, el('div', '', 'realloc ' + val(r.realloc) + '   pending ' + val(r.pending) +
          '   uncorr ' + val(r.uncorr) + '   ruc ' + val(r.ruc)));
        add(det, el('div', '', 'last completed long test: ' + when(r.long_date)));
        if (r.smart_since !== null && r.smart_since !== undefined)
          add(det, el('div', 'unavail', 'smartctl unavailable since ' + (r.smart_since ? when(r.smart_since) : 'never read')));
        (r.log || []).forEach(function (l) {
          add(det, el('div', '', '#' + l.num + '  ' + l.type + '  ' + l.status + '  ' + l.remaining +
            '  at ' + l.life + ' h'));
        });
        add(box, det);
      }
    });
  };
  VIEWS.network = function (box) {
    var n = ex().network || {};
    var kv = el('div', 'kv');
    add(kv, el('span', '', 'relay WireGuard handshake'), el('span', '', n.wg_handshake ? when(n.wg_handshake) : '-'));
    Object.keys(n.f2b || {}).forEach(function (j) {
      add(kv, el('span', '', 'fail2ban ' + j + ' banned'), el('span', '', n.f2b[j]));
    });
    add(box, kv);
    unavailable(box, Object.keys(ex().sources || {}).filter(function (k) { return k.indexOf('f2b_') === 0; }));
    [['conn_in', 'Inbound'], ['conn_out', 'Outbound']].forEach(function (pair) {
      var blk = n[pair[0]];
      if (!blk) return;
      var groups = {};
      (blk.rows || []).forEach(function (r) { (groups[r.cat] = groups[r.cat] || []).push(r); });
      add(box, el('h3', '', pair[1] + ' (' + (blk.rows || []).length + (blk.more ? ', +' + blk.more + ' more' : '') + ')'));
      Object.keys(groups).forEach(function (cat) {
        var key = 'net:' + pair[0] + ':' + cat;
        var head = el('div', 'row');
        add(head, el('span', 'grow', (S.open[key] ? '- ' : '+ ') + cat + ' (' + groups[cat].length + ')'));
        head.addEventListener('click', function (e) { e.stopPropagation(); toggleKey(key); });
        add(box, head);
        if (S.open[key]) {
          var det = el('div', 'detail lines');
          det.addEventListener('click', function (e) { e.stopPropagation(); });
          det.textContent = groups[cat].map(function (r) {
            var a = r.raddr && r.raddr.indexOf(':') >= 0 ? '[' + r.raddr + ']' : r.raddr;
            return r.proto + ' :' + r.lport + '  ' + a + ':' + r.rport;
          }).join('\n');
          add(box, det);
        }
      });
    });
  };
  VIEWS.backups = function (box) {
    var b = ex().backups || {};
    add(box, el('div', 'lines', (b.status || []).join('\n')));
    asOf(box, b);
    (b.datasets || []).forEach(function (ds) {
      var key = 'bk:' + ds.name;
      var head = el('div', 'row');
      add(head, el('span', 'grow', (S.open[key] ? '- ' : '+ ') + ds.name + ' (' + ds.snaps.length + ')'));
      head.addEventListener('click', function (e) { e.stopPropagation(); toggleKey(key); });
      add(box, head);
      (S.open[key] ? ds.snaps : ds.snaps.slice(0, 3)).forEach(function (s) {
        var row = el('div', 'row');
        add(row, el('span', 'w3', s.name), el('span', 'w2', when(s.creation)),
          el('span', 'w2', 'used ' + bytes(s.used)), el('span', 'grow', 'refer ' + bytes(s.referenced)));
        add(box, row);
      });
    });
    if (b.more) add(box, el('div', 'stale', '+' + b.more + ' older snapshots not shown'));
    var pin = el('div', 'pinned');
    buttonRow(pin, ['backup-now']);
    add(box, pin);
  };
  VIEWS.maintenance = function (box) {
    var m = ex().maintenance || {};
    add(box, el('div', 'lines', (m.status || []).join('\n')));
    (m.forced || []).forEach(function (t) {
      add(box, el('div', 'warn', t + ' is forced: it runs at the next 03:00 window that runs, whatever the weekday. ' +
        'cancel: nas-maint skip ' + t));
    });
    var n = nasNow();
    if (m.window_running) {
      add(box, el('h3', '', 'window running'));
    } else if (m.owed !== undefined) {
      var left = m.next_window && n !== null ? Math.max(0, m.next_window - n) : null;
      add(box, el('h3', '', 'tonight 03:00: ' + m.owed + (left !== null ? '  (in ' +
        Math.floor(left / 3600) + ' h ' + Math.floor(left % 3600 / 60) + ' min)' : '')));
    }
    if (m.scan) add(box, el('div', 'lines', 'last scrub: ' + m.scan));
    buttonRow(box, ['scrub-queue', 'short-queue', 'scrub-now', 'short-now']);
  };
  VIEWS.pool = function (box) {
    var p = ex().pool || {};
    asOf(box, p);
    var kv = el('div', 'kv');
    [['health', p.health], ['size', bytes(p.size)], ['allocated', bytes(p.alloc)], ['free', bytes(p.free)],
      ['fragmentation', val(p.frag, '%')], ['capacity', val(p.cap, '%')]].forEach(function (x) {
      add(kv, el('span', '', x[0]), el('span', x[0] === 'health' && x[1] !== 'ONLINE' ? 'bad' : '', val(x[1])));
    });
    add(box, kv);
    add(box, el('h3', '', 'vdevs (read / write / checksum errors)'));
    (p.vdevs || []).forEach(function (v) {
      var row = el('div', 'row');
      var name = el('span', 'grow', v.name);
      name.style.paddingLeft = (v.depth * 14) + 'px';
      add(row, name, el('span', 'w2 ' + (v.state === 'ONLINE' ? '' : 'bad'), v.state),
        el('span', 'w2', val(v.read) + ' / ' + val(v.write) + ' / ' + val(v.cksum)));
      add(box, row);
    });
    add(box, el('h3', '', 'datasets'));
    (p.datasets || []).forEach(function (d) {
      var row = el('div', 'row');
      add(row, el('span', 'grow', d.name), el('span', 'w2', 'used ' + bytes(d.used)),
        el('span', 'w2', 'avail ' + bytes(d.avail)), el('span', 'w1', val(d.ratio, 'x')));
      add(box, row);
    });
  };
  VIEWS.events = function (box) {
    var ev = ex().events || {};
    var f = el('div', 'filter');
    [['3', 'critical'], ['2', 'warning'], ['1', 'info']].forEach(function (s) {
      var lab = el('label'), cb = el('input');
      cb.type = 'checkbox';
      cb.checked = !!S.filter[s[0]];
      cb.addEventListener('change', function () { S.filter[s[0]] = cb.checked; render(); });
      lab.addEventListener('click', function (e) { e.stopPropagation(); });
      add(lab, cb, document.createTextNode(' ' + s[1]));
      add(f, lab);
    });
    add(box, f);
    (ev.lines || []).forEach(function (l, i) {
      if (!S.filter[l.sev]) return;
      var key = 'ev:' + l.ts + ':' + i;
      var row = el('div', 'row' + (S.open[key] ? ' open' : ''));
      add(row, el('span', 'w2', when(l.ts)), el('span', 'w1 sev' + l.sev, l.unacked ? 'NEW' : ''),
        el('span', 'w1', l.src), el('span', 'grow one sev' + l.sev, l.msg));
      row.addEventListener('click', function (e) { e.stopPropagation(); toggleKey(key); });
      add(box, row);
    });
    if (ev.more) add(box, el('div', 'stale', '+' + ev.more + ' older lines not shown'));
  };
  VIEWS.power = function (box) {
    var p = ex().power || {};
    var kv = el('div', 'kv');
    [['UPS status', val(p.status)], ['battery charge', val(p.charge, '%')],
      ['runtime', p.runtime === undefined ? '-' : Math.round(p.runtime / 60) + ' min'],
      ['load', val(p.load, '%')], ['input voltage', val(p.voltage, ' V')],
      ['shutdown gate', p.armed === undefined ? '-' : p.armed ? 'armed' : 'NOT armed'],
      ['on-battery cap', val(p.cap, ' s')]].forEach(function (x) {
      add(kv, el('span', '', x[0]), el('span', '', x[1]));
    });
    add(box, kv);
  };
  VIEWS.health = function (box) {
    var h = ex().health || {};
    asOf(box, h);
    if (h.summary) add(box, el('h3', '', h.summary));
    var groups = [], by = {};
    (h.rows || []).forEach(function (r) {
      if (!by[r.group]) { by[r.group] = []; groups.push(r.group); }
      by[r.group].push(r);
    });
    groups.forEach(function (g) {
      var rows = by[g], bad = rows.filter(function (r) { return r.status !== 'OK'; });
      var key = 'hl:' + g;
      var head = el('div', 'row');
      add(head, el('span', 'grow ' + (bad.length ? 'bad' : ''), (S.open[key] ? '- ' : '+ ') + g +
        ' (' + rows.length + (bad.length ? ', ' + bad.length + ' not OK' : '') + ')'));
      head.addEventListener('click', function (e) { e.stopPropagation(); toggleKey(key); });
      add(box, head);
      (S.open[key] ? rows : bad).forEach(function (r) {
        var row = el('div', 'row');
        add(row, el('span', 'w1 st-' + r.status, r.status), el('span', 'w3', r.item), el('span', 'grow', r.detail));
        add(box, row);
      });
    });
  };

  // ------------------------------------------------------------- frame
  function renderTabs() {
    var nav = document.getElementById('tabs');
    nav.replaceChildren();
    TABS.forEach(function (t) {
      var b = el('button', '', t[1]);
      b.setAttribute('role', 'tab');
      b.setAttribute('aria-selected', S.tab === t[0] ? 'true' : 'false');
      b.addEventListener('click', function (e) {
        e.stopPropagation();
        S.tab = t[0];
        S.reasonOpen = null;
        if (liveShown()) fetchLive();
        render();
      });
      add(nav, b);
    });
  }
  function renderStrip() {
    var s = document.getElementById('strip');
    s.replaceChildren();
    var e = ex(), n = nasNow();
    var stale = !e.ts || n === null || n - e.ts > 240;
    if (S.tab === 'panel') {
      [['live', 'Live'], ['image', 'Image']].forEach(function (v) {
        var b = el('button', S.view === v[0] ? 'on' : '', v[1]);
        b.addEventListener('click', function (ev) {
          ev.stopPropagation();
          S.view = v[0];
          if (liveShown()) fetchLive();
          render();
        });
        add(s, b);
      });
    }
    if (S.tab === 'panel' && S.view === 'live') {
      var age = liveAge();
      var word = S.liveState === 'no data' ? 'no live data' : S.liveState;
      add(s, el('span', word || age === null || age > 10 ? 'stale' : '',
        'live ' + (word || (age === null ? 'connecting' : Math.round(age) + ' s old'))));
    }
    add(s, el('span', stale ? 'stale' : '', 'data as of ' + (e.ts ? when(e.ts) : '-')));
    var exAge = exportAge();
    if (exAge !== null && exAge > 120) {
      add(s, el('span', 'warn', 'data from ' + Math.round(exAge / 60) + ' min ago'));
    } else if (S.snap && exAge === null) {
      add(s, el('span', 'stale', 'age unknown'));
    }
    add(s, el('span', 'dot ' + (S.lastOk === null ? '' : S.lastOk ? 'ok' : 'bad')));
    if (S.tab !== 'panel') add(s, el('span', e.events_unacked ? 'warn' : '', 'events ' + val(e.events_unacked)));
    var la = (S.snap && S.snap.last_action) || {}, parts = [];
    if (la.handed_off && la.handed_off.failed) {
      add(s, el('span', 'warn', 'start FAILED ' + la.handed_off.button + ' ' + when(la.handed_off.time)));
    } else if (la.handed_off) {
      parts.push('handed off ' + la.handed_off.button + ' ' + when(la.handed_off.time));
    }
    if (la.refused) parts.push('refused ' + la.refused.button + ' (' + (REASONS[la.refused.code] || la.refused.code) +
      ') ' + when(la.refused.time));
    if (S.pressReply) parts.push(S.pressReply);
    add(s, el('span', 'grow', parts.join('  |  ')));
    var r = el('button', '', 'refresh');
    r.addEventListener('click', function (ev) { ev.stopPropagation(); fetchSnap(true); });
    add(s, r);
  }
  function render() {
    renderTabs();
    renderStrip();
    var box = document.getElementById('content');
    var top = box.scrollTop;
    box.replaceChildren();
    box.className = '';
    if (S.tab !== 'panel') {
      if (!S.snap) add(box, el('div', 'stale', S.lastOk === false ? 'cannot reach the NAS' : 'loading'));
      unavailable(box, TAB_SOURCES[S.tab] || []);
    }
    VIEWS[S.tab](box);
    box.scrollTop = top;
  }

  // Expansions and pop-overs close on a tap outside or Esc; nothing hovers.
  document.addEventListener('click', function () {
    var changed = S.reasonOpen !== null || Object.keys(S.open).some(function (k) { return S.open[k]; });
    S.reasonOpen = null;
    S.open = {};
    if (!document.getElementById('overlay').hidden) closeOverlay();
    if (changed) render();
  });
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Escape') return;
    S.reasonOpen = null;
    S.open = {};
    closeOverlay();
    render();
  });

  render();
  fetchSnap(false);
  // Snapshot: every 60 s while the page is visible (each fetch marks the
  // GUI as watched, which keeps the fast export running), and at once when
  // it becomes visible again.
  setInterval(function () { if (document.visibilityState === 'visible') fetchSnap(false); }, 60000);
  setInterval(function () { checkPress(); renderStrip(); }, 15000);
  // Live view: every 2 s, only while it is shown and the page is visible.
  if (liveShown()) fetchLive();
  setInterval(function () { if (liveShown()) fetchLive(); }, 2000);
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'visible') fetchSnap(false);
    if (liveShown()) fetchLive();
  });
}());
