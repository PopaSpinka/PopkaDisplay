// PopkaDisplay — видео на экраны (docs/VIDEO.md, «YouTube»). Фоновая часть: страница YouTube не может сама
// соединиться с этим Mac (её правила не пускают к 127.0.0.1), расширение — может. На каждую вкладку — свой WebSocket к
// программе PopkaDisplay (ws://127.0.0.1:47800); сообщения страницы — туда, ответы — обратно. Куски видео приходят
// из вкладки base64 (так их несёт почта расширения) и уходят бинарным сообщением: u32 длина заголовка | JSON | данные.
const HUB = 'ws://127.0.0.1:47800';

chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== 'popka') return;
  let ws = null, open = false, queue = [], alive = true;
  const connect = () => {
    ws = new WebSocket(HUB);
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => { open = true; for (const m of queue) ws.send(m); queue = []; port.postMessage({ t: '_hub', open: true }); };
    ws.onmessage = (e) => { if (typeof e.data === 'string') { try { port.postMessage(JSON.parse(e.data)); } catch (_) {} } };
    ws.onclose = () => {
      const was = open;
      open = false;
      ws = null;
      try { port.postMessage({ t: '_hub', open: false, was }); } catch (_) {}
      if (alive) setTimeout(() => { if (alive && !ws) connect(); }, 2000);   // программу перезапустили — заново
    };
  };
  const send = (m) => { if (open) ws.send(m); else queue.push(m); };
  port.onMessage.addListener((m) => {
    if (m.t === '_connect') { if (!ws) connect(); return; }
    if (m.t === '_reload') { chrome.runtime.reload(); return; }   // проверка: расширение — заново с диска (docs/VIDEO.md)
    if (m.t === '_bin') {   // кусок видео: заголовок JSON + данные (base64)
      const head = new TextEncoder().encode(JSON.stringify(m.head));
      const bin = Uint8Array.from(atob(m.b64), (c) => c.charCodeAt(0));
      const out = new Uint8Array(4 + head.length + bin.length);
      new DataView(out.buffer).setUint32(0, head.length, true);
      out.set(head, 4);
      out.set(bin, 4 + head.length);
      send(out.buffer);
      return;
    }
    send(JSON.stringify(m));
  });
  port.onDisconnect.addListener(() => { alive = false; if (ws) ws.close(); });
});
