// PopkaDisplay — мост между страницей YouTube (page.js, её мир) и фоновой частью (sw.js). Страница шлёт
// window.postMessage({ __popka: … }); куски видео (ArrayBuffer) — переводятся в base64 и уходят в фоновую часть.
(() => {
  let port = null;
  const toPage = (m) => window.postMessage({ __popkaIn: m }, '*');
  const connect = () => {
    port = chrome.runtime.connect({ name: 'popka' });
    port.onMessage.addListener(toPage);
    port.onDisconnect.addListener(() => { port = null; toPage({ t: '_hub', open: false, was: true }); setTimeout(connect, 2000); });
    port.postMessage({ t: '_connect' });
  };
  const b64 = (buf) => {
    const u = new Uint8Array(buf);
    let s = '';
    for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000));
    return btoa(s);
  };
  window.addEventListener('message', (e) => {
    if (e.source !== window || !e.data || !e.data.__popka) return;
    const m = e.data.__popka;
    if (!port) connect();
    if (m.t === '_bin') port.postMessage({ t: '_bin', head: m.head, b64: b64(m.data) });
    else port.postMessage(m);
  });
  connect();
})();
