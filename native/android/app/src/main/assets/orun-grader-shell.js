// Native layer for the trusted orun-grader.netlify.app main frame only.
// 1) Reports the colours painted at the top and bottom edges so the system-bar strips match.
// 2) Hands this document's blob/data downloads (PDF, Excel, CSV, photos) to the app, because
//    Android WebView cannot save blob: URLs itself. Only bytes are sent, never URLs to fetch.
// 3) window.print() and pending-window previews (window.open then .location = blob) go native.
(() => {
  if (window !== window.top || location.origin !== 'https://orun-grader.netlify.app' || window.__orunGraderShellReady) return;
  window.__orunGraderShellReady = true;
  const bridge = window.__orunGraderShell;
  if (!bridge) return;
  const send = o => { try { bridge.postMessage(JSON.stringify(o)); } catch (_) { /* page navigated */ } };
  const root = document.documentElement;
  root.setAttribute('data-native-app', 'android');
  const style = document.createElement('style');
  style.textContent = 'html{-webkit-tap-highlight-color:transparent}' +
    'button,nav,label,[role=button],[role=tab],[role=menuitem]{-webkit-user-select:none;user-select:none}' +
    'iframe[title="Powered by Netlify"]{display:none!important}';
  (document.head || root).appendChild(style);

  // ---- files ----
  const max = 25 * 1024 * 1024;
  const blobs = new Map();
  const create = URL.createObjectURL.bind(URL), revoke = URL.revokeObjectURL.bind(URL);
  URL.createObjectURL = function (blob) { const u = create(blob); if (blob instanceof Blob) blobs.set(u, blob); return u; };
  URL.revokeObjectURL = function (u) { blobs.delete(u); return revoke(u); };
  let busy = false;
  async function transfer(href, name, held, preview) {
    if (busy) return;
    busy = true;
    try {
      if (href.startsWith('blob:') && !href.startsWith('blob:https://orun-grader.netlify.app/')) throw Error('Origin');
      const blob = held || await (await fetch(href)).blob();
      if (!blob.size || blob.size > max) throw Error('Size');
      send({ op: 'begin', name: String(name || 'export').slice(0, 200), mime: String(blob.type || '').slice(0, 200), size: blob.size, preview: !!preview });
      for (let offset = 0; offset < blob.size; offset += 196608) {
        const bytes = new Uint8Array(await blob.slice(offset, offset + 196608).arrayBuffer());
        let binary = '';
        for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
        send({ op: 'chunk', data: btoa(binary) });
      }
      send({ op: 'end' });
    } catch (_) { send({ op: 'error' }); }
    finally { busy = false; }
  }
  function intercept(a, event) {
    if (!(a instanceof HTMLAnchorElement) || !a.hasAttribute('download')) return false;
    const href = a.href;
    if (!href.startsWith('blob:') && !href.startsWith('data:')) return false;
    if (event) { event.preventDefault(); event.stopImmediatePropagation(); }
    void transfer(href, a.download || 'export', blobs.get(href), false);
    return true;
  }
  const click = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function () { if (!intercept(this)) return click.call(this); };
  const dispatch = HTMLAnchorElement.prototype.dispatchEvent;
  HTMLAnchorElement.prototype.dispatchEvent = function (e) { if (e.type === 'click' && intercept(this, e)) return false; return dispatch.call(this, e); };
  document.addEventListener('click', e => { const a = e.target instanceof Element ? e.target.closest('a') : null; intercept(a, e); }, true);
  window.saveAs = function (blob, name) { if (blob instanceof Blob) void transfer('', name || 'export', blob, false); };

  const extFor = type => ({ 'application/pdf': 'pdf', 'image/jpeg': 'jpg', 'image/png': 'png' })[String(type || '').split(';')[0]] || 'pdf';
  const preview = href => {
    if (href.startsWith('blob:') || href.startsWith('data:')) {
      const held = blobs.get(href);
      const type = held ? held.type : (href.startsWith('data:') ? href.slice(5, href.indexOf(';')) : '');
      void transfer(href, 'preview.' + extFor(type), held, true);
    } else if (/^https:/i.test(href)) { location.href = href; }
  };
  window.open = function (u) {
    const url = u == null ? '' : String(u);
    if (url !== '' && url !== 'about:blank') { preview(url); return null; }
    const pending = { closed: false, opener: window, focus() {}, blur() {}, close() { this.closed = true; } };
    const go = v => { if (pending.closed) return; pending.closed = true; preview(String(v)); };
    Object.defineProperty(pending, 'location', { get() { return { href: 'about:blank', assign: go, replace: go }; }, set: go });
    return pending;
  };
  window.print = function () { send({ op: 'print', title: String(document.title || '').slice(0, 100) }); };

  // ---- system-bar colours ----
  const parse = value => {
    const m = /rgba?\(([^)]+)\)/.exec(value || '');
    if (!m) return null;
    const p = m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat);
    return (p.length < 4 || p[3] >= 0.9) ? p.slice(0, 3).map(Math.round) : null;
  };
  const at = (y, x = innerWidth / 2) => {
    let el = document.elementFromPoint(x, y);
    while (el && el !== root) { const c = parse(getComputedStyle(el).backgroundColor); if (c) return c; el = el.parentElement; }
    return document.body ? parse(getComputedStyle(document.body).backgroundColor) : null;
  };
  let last = '', timer = 0;
  const report = (delay = 80) => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      const top = at(2) || at(14), bottom = at(innerHeight - 2, 2) || top;
      if (!top) return;
      const message = JSON.stringify({ op: 'chrome', top, bottom });
      if (message === last) return;
      last = message;
      bridge.postMessage(message);
    }, delay);
  };
  for (const name of ['pushState', 'replaceState']) {
    const original = history[name];
    history[name] = function () { const result = original.apply(this, arguments); report(260); return result; };
  }
  addEventListener('popstate', () => report(260));
  addEventListener('hashchange', () => report(260));
  addEventListener('resize', () => report(160));
  addEventListener('scroll', () => report(220), true);
  const start = () => {
    report(0);
    new MutationObserver(() => report(120)).observe(root, { attributes: true, attributeFilter: ['data-theme', 'class'] });
    const app = document.getElementById('app');
    if (app) new MutationObserver(() => report(200)).observe(app, { childList: true });
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
  addEventListener('load', () => { report(0); setTimeout(() => report(0), 700); });
})();
