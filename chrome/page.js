// PopkaDisplay — видео с YouTube на экраны (docs/VIDEO.md, «YouTube»). Работает в мире страницы, раньше плеера:
//  1) прячет AV1 — YouTube отдаёт VP9 или H.264 (у планшета нет распаковки AV1, Малинке так легче);
//  2) копирует каждый кусок видеодорожки, который страница кладёт в <video> (MSE: SourceBuffer.appendBuffer), с временем,
//     что он добавил; скачанное с начала видео хранится (до 300 МБ) — экран сразу получает запас;
//  3) значки экранов в панели плеера (монитор Малинки, планшет): нажал — видео туда, звук остаётся здесь; ещё раз —
//     обратно; можно оба;
//  4) линия времени — какой момент слышен когда, по часам Mac (как у прежнего веб-плеера);
//  5) просьбы программы (клавиши Малинки при закрытой крышке): пауза/плей, перемотка.
// Связь с программой — через мост (bridge.js) и фоновую часть (sw.js): страница YouTube сама к 127.0.0.1 не пускает.
(() => {
  'use strict';
  if (window.__popkaHooked) return;
  // язык надписей — как у браузера: русский, иначе английский
  const RU = /^ru\b/i.test(navigator.language || '');
  const L = (en, ru) => (RU ? ru : en);
  window.__popkaHooked = true;

  // ── 1. без AV1 ──
  const av1 = (t) => typeof t === 'string' && /av01/i.test(t);
  const isTypeSupported = MediaSource.isTypeSupported.bind(MediaSource);
  MediaSource.isTypeSupported = (t) => (av1(t) ? false : isTypeSupported(t));
  const canPlayType = HTMLMediaElement.prototype.canPlayType;
  HTMLMediaElement.prototype.canPlayType = function (t) { return av1(t) ? '' : canPlayType.call(this, t); };
  if (navigator.mediaCapabilities && navigator.mediaCapabilities.decodingInfo) {
    const decodingInfo = navigator.mediaCapabilities.decodingInfo.bind(navigator.mediaCapabilities);
    navigator.mediaCapabilities.decodingInfo = (cfg) =>
      av1(cfg && cfg.video && cfg.video.contentType) ? Promise.resolve({ supported: false, smooth: false, powerEfficient: false }) : decodingInfo(cfg);
  }

  // ── 2. куски видео ──
  const RETAIN = 300 * 1024 * 1024;
  const sbTrack = new WeakMap();    // SourceBuffer → дорожка
  const msTrack = new WeakMap();    // MediaSource → дорожка
  const urlMs = new Map();          // blob:-адрес → MediaSource
  let trackSeq = 0;
  const createObjectURL = URL.createObjectURL;
  URL.createObjectURL = function (o) {
    const u = createObjectURL.call(URL, o);
    if (o instanceof MediaSource) urlMs.set(u, o);
    return u;
  };
  const addSourceBuffer = MediaSource.prototype.addSourceBuffer;
  MediaSource.prototype.addSourceBuffer = function (mime) {
    const sb = addSourceBuffer.call(this, mime);
    if (/^video\//i.test(mime)) {
      const tr = { id: ++trackSeq, mime, recs: [], bytes: 0 };
      sbTrack.set(sb, tr);
      msTrack.set(this, tr);
    }
    return sb;
  };
  const ranges = (sb) => {
    try { const b = sb.buffered, r = []; for (let i = 0; i < b.length; i++) r.push([b.start(i), b.end(i)]); return r; } catch (_) { return []; }
  };
  // что добавилось к прежним промежуткам: [начало, конец] или null
  const added = (before, after) => {
    let s = Infinity, e = -Infinity;
    for (const [a, b] of after) {
      let pos = a;
      for (const [c, d] of before) {
        if (d <= pos || c >= b) continue;
        if (c > pos) { s = Math.min(s, pos); e = Math.max(e, c); }
        pos = Math.max(pos, d);
      }
      if (pos < b - 0.001) { s = Math.min(s, pos); e = Math.max(e, b); }
    }
    return s < e ? [s, e] : null;
  };
  const appendBuffer = SourceBuffer.prototype.appendBuffer;
  SourceBuffer.prototype.appendBuffer = function (data) {
    const tr = sbTrack.get(this);
    if (tr) {
      const buf = data instanceof ArrayBuffer ? data.slice(0) : data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength);
      const rec = { data: buf, start: null, end: null };
      const before = ranges(this), sb = this;
      const done = () => {
        sb.removeEventListener('updateend', done);
        const a = added(before, ranges(sb));
        if (a) { rec.start = a[0]; rec.end = a[1]; }
        record(tr, rec);
      };
      this.addEventListener('updateend', done);
    }
    return appendBuffer.call(this, data);
  };

  const isInit = (rec) => {
    const u = new Uint8Array(rec.data, 0, Math.min(8, rec.data.byteLength));
    return (u[0] === 0x1A && u[1] === 0x45 && u[2] === 0xDF && u[3] === 0xA3) || String.fromCharCode(u[4], u[5], u[6], u[7]) === 'ftyp';
  };
  function record(tr, rec) {
    tr.recs.push(rec);
    tr.bytes += rec.data.byteLength;
    while (tr.bytes > RETAIN && tr.recs.length > 2) { tr.bytes -= tr.recs[1].data.byteLength; tr.recs.splice(1, 1); }   // первый — заголовок
    if (cast && cast.track === tr) sendRec(cast.sid, rec);
  }
  function sendRec(sid, rec) {
    const copy = rec.data.slice(0);
    window.postMessage({ __popka: { t: '_bin', head: { t: 'append', sid, start: rec.start, end: rec.end }, data: copy } }, '*', [copy]);
  }

  // ── связь с программой ──
  const send = (m) => window.postMessage({ __popka: m }, '*');
  let hubOpen = false, screens = [], clockOffset = null, cast = null;
  const samples = [];
  let pingSeq = 0, pingTimer = null;
  const macNow = () => performance.now() + clockOffset;
  window.addEventListener('message', (e) => {
    if (e.source === window && e.data && e.data.__popkaIn) onHub(e.data.__popkaIn);
  });

  function onHub(m) {
    switch (m.t) {
      case '_hub':
        hubOpen = m.open;
        if (m.open) {
          samples.length = 0;
          send({ t: 'hello' });
          let burst = 0;
          clearInterval(pingTimer);
          pingTimer = setInterval(() => {
            send({ t: 'ping', id: ++pingSeq, p: performance.now() });
            if (++burst === 10) { clearInterval(pingTimer); pingTimer = setInterval(() => send({ t: 'ping', id: ++pingSeq, p: performance.now() }), 2000); }
          }, 100);
        } else {
          clearInterval(pingTimer);
          screens = [];
          if (cast) end(m.was ? L('Lost connection to PopkaDisplay on the Mac', 'Связь с PopkaDisplay на Mac пропала') : null);
        }
        ui();
        break;
      case 'pong': {
        const t1 = performance.now();
        samples.push({ rtt: t1 - m.p, off: m.m - (m.p + t1) / 2 });
        if (samples.length > 20) samples.shift();
        clockOffset = samples.reduce((a, b) => (b.rtt < a.rtt ? b : a)).off;
        break;
      }
      case 'state':
        screens = Array.isArray(m.screens) ? m.screens : [];
        if (cast) for (const id of [...cast.on]) if (!screens.some((s) => s.id === id)) drop(id, false);
        ui();
        break;
      case 'shown':
        if (cast && m.sid === cast.sid) { cast.shown = true; ui(); }
        break;
      case 'error':
      case 'stopped':
        if (cast && m.sid === cast.sid) drop(m.screen, false);
        break;
      // 5. клавиши Малинки (крышка закрыта): пробел, Esc (пауза — и «stopped» следом), ← →
      case 'playpause':
      case 'pause':
      case 'seek':
        if (cast && m.sid === cast.sid) command(m);
        break;
    }
  }

  // Через плеер YouTube (его кнопки и время — в лад), нет его — через сам <video>.
  function command(m) {
    const p = document.getElementById('movie_player'), v = cast.video;
    const api = p && typeof p.getPlayerState === 'function';
    const paused = api ? p.getPlayerState() !== 1 && p.getPlayerState() !== 3 : v.paused;
    if (m.t === 'pause' || (m.t === 'playpause' && !paused)) { if (api) p.pauseVideo(); else v.pause(); return; }
    if (m.t === 'playpause') { if (api) p.playVideo(); else v.play(); return; }
    const to = Math.max(0, Math.min((api ? p.getCurrentTime() : v.currentTime) + (+m.by || 0), (v.duration || Infinity) - 1));
    if (api) p.seekTo(to, true); else v.currentTime = to;
  }

  // ── 3. показ на экранах ──
  const mainVideo = () => document.querySelector('#movie_player video.html5-main-video') || document.querySelector('#movie_player video');
  const trackOf = (v) => { const ms = v && urlMs.get(v.src); return ms ? msTrack.get(ms) : null; };
  const NAMES = RU ? { monitor: 'мониторе Малинки', tablet: 'планшете' } : { monitor: 'the Pi monitor', tablet: 'the tablet' };
  const name = (id) => NAMES[id] || ((screens.find((s) => s.id === id) || {}).name) || L('the screen', 'экране');

  function toggle(id) {
    if (cast && cast.on.has(id)) { drop(id, true); return; }
    if (cast) { cast.on.add(id); wantQuality(); load(id); ui(); return; }
    start(new Set([id]));
  }

  function start(on) {
    const v = mainVideo(), tr = trackOf(v);
    if (!hubOpen || clockOffset === null || !v || !tr) return;
    cast = { sid: 'yt' + Math.random().toString(36).slice(2, 10), video: v, track: tr, on, shown: false, last: null, sentAt: 0,
             intercepts: [], waiting: false, videoId: videoId() };
    wantQuality();
    resend(on);
    cast.timer = setInterval(tick, 250);
    ui();
  }

  // Заголовки и куски дорожки — Mac: сперва нужное сейчас (от ~8 с назад до 3 с вперёд), между — «показать» на
  // экранах on (если есть), потом — остальной запас вперёд.
  function resend(on) {
    const c = cast, tr = c.track, v = c.video;
    send({ t: 'mse', sid: c.sid, mime: tr.mime });
    // Скачанное: сперва — заголовки и то, что нужно сейчас (от ~8 с до текущего места и на 3 с вперёд), сразу «показать»
    // (экран начнёт открывать), потом — остальной запас вперёд. Прошлое дальше 8 с — не нужно (было: весь запас до
    // «показать» — десятки МБ, экран ждал).
    // Порядок кусков — как у страницы, всегда: Mac склеивает их в один поток. Делить — только по месту в списке (было:
    // каждый кусок отдельно по времени — а у YouTube многие куски без времени, продолжения блока; они уходили раньше
    // начала своего блока, поток рвался, Малинка через 3–5 с спотыкалась: «exceeds containing master element»).
    const t = v.currentTime, recs = tr.recs;
    let from = 0, init = -1, split = recs.length;
    recs.forEach((r, i) => { if (r.start !== null && r.start <= t - 8) from = i; });
    for (let i = 0; i <= from && i < recs.length; i++) if (isInit(recs[i])) init = i;
    for (let i = from; i < recs.length; i++) if (recs[i].start !== null && recs[i].start > t + 3) { split = i; break; }
    if (init >= 0 && init < from) sendRec(c.sid, recs[init]);
    for (let i = from; i < split; i++) sendRec(c.sid, recs[i]);
    if (on) for (const id of on) load(id);
    for (let i = split; i < recs.length; i++) sendRec(c.sid, recs[i]);
  }

  const videoId = () => {
    try { const d = document.getElementById('movie_player').getVideoData(); if (d && d.video_id) return d.video_id; } catch (_) {}
    return new URLSearchParams(location.search).get('v');
  };

  function load(id) {
    const c = cast;
    send({ t: 'cast', sid: c.sid, screen: id, mode: 'mse', title: document.title, media: c.video.currentTime, rate: rate(), at: macNow() });
  }

  function drop(id, notify) {
    if (!cast) return;
    if (!id) { end(null); return; }
    if (!cast.on.has(id)) return;
    cast.on.delete(id);
    if (notify) send({ t: 'stop', sid: cast.sid, screen: id });
    if (!cast.on.size) end(null); else ui();
  }

  function end(notify) {
    if (!cast) return;
    clearInterval(cast.timer);
    send({ t: 'stop', sid: cast.sid });
    cast = null;
    ui();
  }

  // Качество: смена качества — YouTube пересоздаёт плеер (картинка «вспыхивает», время на миг — 0, экран открывает
  // заново). Поэтому не трогать, кроме одного: планшету выше 1080p — снизить до 1080p (его видеочип 1440p60 VP9 тянет
  // только ~47 к/с: кадры опаздывали, включение — секунды). Монитору — что играет (Малинка тянет и 1440p).
  function wantQuality() {
    const p = document.getElementById('movie_player');
    try {
      if (!(cast && cast.on.has('tablet'))) return;
      const cur = p.getPlaybackQuality();
      if (!['hd1440', 'hd2160', 'hd2880', 'highres'].includes(cur)) return;
      const levels = p.getAvailableQualityLevels();
      const q = ['hd1080', 'hd720'].find((x) => levels.includes(x));
      if (q && p.setPlaybackQualityRange) p.setPlaybackQualityRange(q, q);
    } catch (_) {}
  }

  // ── 4. линия времени ──
  const rate = () => {
    const c = cast;
    if (!c) return 0;
    const v = c.video;
    return v.paused || v.seeking || v.ended || c.waiting ? 0 : v.playbackRate;
  };
  function tick() {
    const c = cast;
    if (!c || clockOffset === null) return;
    // новое видео на странице (перешли к другому) — показывать его; ушли со страницы видео — вернуть сюда
    const v = mainVideo(), tr = trackOf(v);
    if (!v || !tr) { if (!c.goneAt) c.goneAt = performance.now(); if (performance.now() - c.goneAt > 2000) end(true); return; }
    c.goneAt = 0;
    if (tr !== c.track || v !== c.video) c.rebuiltAt = performance.now();
    if (tr !== c.track || v !== c.video) {
      // YouTube пересоздаёт плеер и для того же видео (смена качества — «вспыхивает»): тот же номер, тот же запас на
      // Mac, туда — новый заголовок и куски; другое видео — показ заново (было: всегда заново с пустым запасом — Mac
      // отвечал экрану «данных нет», значок гас)
      if (videoId() === c.videoId) { c.track = tr; c.video = v; resend(); }
      else { const on = c.on; end(true); start(on); return; }
    }
    const r = rate(), p = performance.now(), ct = v.currentTime;
    // плеер перестраивается (смена качества): время ещё не настоящее (было: 0,6 с вместо 325 — экран открывал заново
    // с начала) — молчать, пока видео не готово, и 3 с после пересоздания не верить прыжкам больше 5 с
    if (v.readyState < 2) return;
    if (c.rebuiltAt && p - c.rebuiltAt < 3000 && c.last && Math.abs(ct - c.last.media) > 5) return;
    if (r === 0) {
      if (!c.last || c.last.r !== 0 || Math.abs(c.last.media - ct) > 0.001 || p - c.sentAt > 2000) timeline(ct, p, 0);
      return;
    }
    c.intercepts.push(ct - r * p / 1000);
    if (c.intercepts.length > 9) c.intercepts.shift();
    const sorted = c.intercepts.slice().sort((a, b) => a - b);
    const media = sorted[sorted.length >> 1] + r * p / 1000;
    const predicted = c.last && c.last.r === r ? c.last.media + r * (p - c.last.p) / 1000 : NaN;
    if (!(Math.abs(predicted - media) <= 0.004) || p - c.sentAt > 2000) timeline(media, p, r);
  }
  function timeline(media, p, r) {
    cast.last = { media, p, r };
    cast.sentAt = p;
    send({ t: 'tl', sid: cast.sid, media, rate: r, at: p + clockOffset });
  }
  const jump = () => { if (cast) { cast.intercepts = []; tick(); } };
  document.addEventListener('seeking', jump, true);
  document.addEventListener('seeked', jump, true);
  document.addEventListener('play', jump, true);
  document.addEventListener('pause', jump, true);
  document.addEventListener('ratechange', jump, true);
  document.addEventListener('waiting', (e) => { if (cast && e.target === cast.video) { cast.waiting = true; jump(); } }, true);
  document.addEventListener('playing', (e) => { if (cast && e.target === cast.video) { cast.waiting = false; jump(); } }, true);

  // ── значки и табличка ──
  const SVG = 'http://www.w3.org/2000/svg';
  const icon = (id) => {
    const s = document.createElementNS(SVG, 'svg');
    s.setAttribute('viewBox', '0 0 24 24');
    s.setAttribute('width', '24'); s.setAttribute('height', '24');
    s.setAttribute('fill', 'none'); s.setAttribute('stroke', 'currentColor'); s.setAttribute('stroke-width', '1.7');
    const add = (tag, attrs) => { const e = document.createElementNS(SVG, tag); for (const k in attrs) e.setAttribute(k, attrs[k]); s.appendChild(e); };
    if (id === 'tablet') { add('rect', { x: 3, y: 5, width: 18, height: 14, rx: 2.2 }); add('circle', { cx: 12, cy: 17, r: 0.7, fill: 'currentColor' }); }
    else { add('rect', { x: 2.5, y: 4, width: 19, height: 12.5, rx: 1.8 }); add('path', { d: 'M9 20h6M12 16.5V20' }); }
    return s;
  };
  let box = null, cover = null;
  function ui() {
    const player = document.getElementById('movie_player');
    const right = player && player.querySelector('.ytp-right-controls');
    if (right && (!box || !right.contains(box))) {
      box = document.createElement('span');
      box.style.display = 'inline-flex';
      box.style.verticalAlign = 'top';
      right.insertBefore(box, right.firstChild);
    }
    if (box) {
      const ids = hubOpen ? screens.map((s) => s.id) : [];
      if (box.dataset.ids !== ids.join(',')) {
        box.dataset.ids = ids.join(',');
        box.textContent = '';
        for (const id of ids) {
          const b = document.createElement('button');
          b.className = 'ytp-button';
          b.dataset.screen = id;
          b.style.display = 'inline-flex'; b.style.alignItems = 'center'; b.style.justifyContent = 'center';
          b.appendChild(icon(id));
          b.addEventListener('click', (e) => { e.stopPropagation(); toggle(id); });
          box.appendChild(b);
        }
      }
      for (const b of box.children) {
        const id = b.dataset.screen, on = !!(cast && cast.on.has(id));
        const label = RU
          ? (on ? 'Смотреть здесь (убрать с ' + name(id).replace(/е( |$)/, 'а$1') + ')' : 'Показать на ' + name(id) + ' (звук останется здесь)')
          : (on ? 'Watch here (take off ' + name(id) + ')' : 'Show on ' + name(id) + ' (sound stays here)');
        b.title = label; b.setAttribute('aria-label', label);
        b.style.color = on ? '#4da3ff' : '';
      }
    }
    if (player && !cover) {
      cover = document.createElement('div');
      Object.assign(cover.style, { position: 'absolute', inset: '0', zIndex: '11', background: '#000', display: 'none',
        alignItems: 'center', justifyContent: 'center', flexDirection: 'column', gap: '10px', color: '#d6d6d6',
        font: '300 26px Roboto, Arial, sans-serif', pointerEvents: 'none' });
      const t = document.createElement('div'), sub = document.createElement('div');
      Object.assign(sub.style, { fontSize: '16px', color: '#8a8a8a' });
      sub.textContent = L('sound plays here', 'звук — здесь');
      cover.append(t, sub);
      player.appendChild(cover);
    }
    if (cover) {
      const showing = !!(cast && cast.shown);
      cover.style.display = showing ? 'flex' : 'none';
      if (showing) cover.firstChild.textContent = L('Playing on ', 'Воспроизводится на ') + [...cast.on].map(name).join(L(' and ', ' и '));
    }
  }
  // плеер YouTube перестраивает панель при переходах — значки на место
  setInterval(ui, 1000);

  // Для проверки (консоль страницы): что сейчас — и перезагрузить расширение с диска после правок.
  window.__popka = {
    state: () => {
      const v = mainVideo(), tr = trackOf(v);
      return { hub: hubOpen, screens: screens.map((s) => s.id), clock: clockOffset, videoId: videoId(),
               track: tr && { id: tr.id, mime: tr.mime, recs: tr.recs.length, mb: +(tr.bytes / 1048576).toFixed(1),
                              last: tr.recs.slice(-3).map((r) => [r.start, r.end, r.data.byteLength]) },
               cast: cast && { sid: cast.sid, on: [...cast.on], shown: cast.shown, track: cast.track.id, videoId: cast.videoId } };
    },
    reload: () => send({ t: '_reload' }),
  };
})();
