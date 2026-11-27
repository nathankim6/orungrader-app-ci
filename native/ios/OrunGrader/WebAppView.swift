import SwiftUI
import WebKit
import AVFoundation
import SafariServices
import UniformTypeIdentifiers
import AuthenticationServices
import Network
import QuickLook

/// Google sign-in for staff runs in the system authentication sheet (Google blocks embedded
/// web views). Only the project's Supabase authorize endpoint is handed over; the result
/// returns through this app-only callback and is loaded back into the trusted web view.
enum NativeAuth {
    static let scheme = "com.orungrader.app"
    static let callback = "com.orungrader.app://auth-callback"
    static let authHost = "jpanpwbdlhsxnyaldddm.supabase.co"
    static func isAuthorize(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == authHost && url.path == "/auth/v1/authorize"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }
    static func isCallback(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == scheme && url.host == "auth-callback" && url.user == nil && url.password == nil
    }
}

// Export bridge deliberately accepts bytes, never paths or remote URLs.
private enum ExportPolicy {
    static let limit = 25 * 1024 * 1024
    static func trusted(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "orun-grader.netlify.app" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }
    static let types: [String: Set<String>] = [
        "pdf": ["application/pdf"],
        "xlsx": ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"],
        "docx": ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"],
        "png": ["image/png"], "jpg": ["image/jpeg"], "jpeg": ["image/jpeg"], "zip": ["application/zip", "application/x-zip-compressed"],
        "csv": ["text/csv", "application/csv"],
        "xls": ["application/vnd.ms-excel"]
    ]
    static func filename(_ raw: String, mime: String) -> String? {
        let mime = mime.lowercased().split(separator: ";").first.map(String.init) ?? ""
        let basename = raw.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? "export"
        let ext = (basename as NSString).pathExtension.lowercased()
        guard let accepted = types[ext], accepted.contains(mime) || mime == "application/octet-stream" || mime.isEmpty else { return nil }
        let stem = (basename as NSString).deletingPathExtension
        let safe = String(stem.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet(charactersIn: "/\\:<>\"|?*\u{202A}\u{202B}\u{202D}\u{202E}\u{202C}\u{2066}\u{2067}\u{2068}\u{2069}").contains($0) }.prefix(100)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return (safe.isEmpty ? "export" : safe) + "." + ext
    }
    static func validHeader(_ data: Data, ext: String) -> Bool {
        let b = [UInt8](data.prefix(8))
        switch ext {
        case "pdf": return b.starts(with: [0x25,0x50,0x44,0x46,0x2D])
        case "docx", "xlsx", "zip": return b.starts(with: [0x50,0x4B,0x03,0x04]) || b.starts(with: [0x50,0x4B,0x05,0x06])
        case "png": return b == [137,80,78,71,13,10,26,10]
        case "jpg", "jpeg": return b.starts(with: [0xFF,0xD8,0xFF])
        case "xls": return b == [208,207,17,224,161,177,26,225] || b.starts(with: [0x50,0x4B,0x03,0x04])
        case "csv": return String(data: data, encoding: .utf8) != nil && !data.contains(0)
        default: return false
        }
    }
}

private final class ExportMessageProxy: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: WebSession?
    @MainActor func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard let owner else { replyHandler(nil, "Export unavailable"); return }
        owner.receiveExport(message, reply: replyHandler)
    }
}

struct WebExportFile: Identifiable { let id = UUID(); let url: URL }

private final class PreviewSource: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    let url: URL
    let done: () -> Void
    init(url: URL, done: @escaping () -> Void) { self.url = url; self.done = done }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    func previewControllerDidDismiss(_ controller: QLPreviewController) { done() }
}
struct WebExportSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// UIKit owns pagination/print CSS and system print/PDF preview. No HTML or URLs
// are accepted by the bridge, only the already trusted WKWebView's formatter.
struct WebPrintSource: Identifiable { let id = UUID(); let webView: WKWebView }
struct WebPrintSheet: UIViewControllerRepresentable {
    let source: WebPrintSource
    let finished: () -> Void
    func makeUIViewController(context: Context) -> WebPrintHost {
        WebPrintHost(webView: source.webView, finished: finished)
    }
    func updateUIViewController(_ controller: WebPrintHost, context: Context) {}
    static func dismantleUIViewController(_ controller: WebPrintHost, coordinator: ()) { controller.cancelPrinting() }
}
final class WebPrintHost: UIViewController {
    private let webView: WKWebView
    private let finished: () -> Void
    private var started = false
    private let printer = UIPrintInteractionController()
    init(webView: WKWebView, finished: @escaping () -> Void) {
        self.webView = webView; self.finished = finished
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        let label = UILabel(); label.text = "인쇄 · PDF 미리보기 여는 중…"; label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: view.centerXAnchor), label.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }; started = true
        let info = UIPrintInfo(dictionary: nil); info.jobName = String((webView.title ?? "옳은 AI채점").prefix(100)); info.outputType = .general
        printer.printInfo = info; printer.printFormatter = webView.viewPrintFormatter()
        let completion: UIPrintInteractionController.CompletionHandler = { [weak self] _, _, error in
            guard let self else { return }
            if error != nil {
                let alert = UIAlertController(title: "인쇄를 열지 못했어요", message: "다시 시도해 주세요. PDF는 인쇄 미리보기의 공유 메뉴에서 파일에 저장할 수 있어요.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "확인", style: .default) { _ in self.finished() }); self.present(alert, animated: true)
            } else { self.finished() }
        }
        let presented: Bool
        if traitCollection.userInterfaceIdiom == .pad {
            presented = printer.present(from: CGRect(x: view.bounds.midX, y: view.safeAreaInsets.top + 1, width: 1, height: 1), in: view, animated: true, completionHandler: completion)
        } else { presented = printer.present(animated: true, completionHandler: completion) }
        if !presented {
            let alert = UIAlertController(title: "인쇄를 열지 못했어요", message: "잠시 후 다시 시도해 주세요.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "확인", style: .default) { _ in self.finished() }); present(alert, animated: true)
        }
    }
    func cancelPrinting() { printer.dismiss(animated: false) }
}

private let exportScript = #"""
(() => {
  if (window !== window.top || location.origin !== 'https://orun-grader.netlify.app') return;
  const handler = window.webkit.messageHandlers.orunExport;
  const max = 25 * 1024 * 1024;
  const blobs = new Map();
  const create = URL.createObjectURL.bind(URL), revoke = URL.revokeObjectURL.bind(URL);
  URL.createObjectURL = function(blob) { const u = create(blob); if (blob instanceof Blob) blobs.set(u, blob); return u; };
  URL.revokeObjectURL = function(u) { blobs.delete(u); return revoke(u); };
  let gesture = 0, busy = false;
  for (const type of ['pointerdown', 'keydown', 'click']) document.addEventListener(type, e => {
    if (!e.isTrusted) return;
    gesture = Date.now();
    handler.postMessage({op:'gesture'}).catch(() => {});
  }, true);
  const report = () => handler.postMessage({op:'error'}).catch(() => {});
  window.print = function() {
    if (Date.now() - gesture > 120000 || document.documentElement.outerHTML.length > max) { report(); return; }
    handler.postMessage({op:'print'}).catch(report);
  };
  async function send(href, name, heldBlob, preview) {
    if (busy) { report(); return; }
    busy = true;
    try {
      if (Date.now() - gesture > 120000) throw Error('User action required');
      // No native or JS arbitrary URL fetch. Only this document's blob URLs and bounded data URLs.
      if (href.startsWith('blob:') && !href.startsWith('blob:https://orun-grader.netlify.app/')) throw Error('Origin');
      if (href.startsWith('data:') && href.length > Math.ceil(max * 4 / 3) + 1024) throw Error('Size');
      const blob = heldBlob || await (await fetch(href)).blob();
      if (!blob.size || blob.size > max) throw Error('Size');
      await handler.postMessage({op:'begin', name, mime:blob.type, size:blob.size, preview: !!preview});
      for (let offset = 0; offset < blob.size; offset += 196608) {
        const bytes = new Uint8Array(await blob.slice(offset, offset + 196608).arrayBuffer());
        let binary = '';
        for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
        await handler.postMessage({op:'chunk', data:btoa(binary)});
      }
      await handler.postMessage({op:'end'});
    } catch (_) { report(); }
    finally { busy = false; }
  }
  // The page opens an empty window first and assigns its location later (PDF/photo preview).
  // In the app that becomes a native preview for this document's blob/data URLs; https
  // targets go through normal navigation policy (system browser sheet).
  const extFor = type => ({'application/pdf':'pdf','image/jpeg':'jpg','image/png':'png'})[String(type || '').split(';')[0]] || 'pdf';
  const preview = href => {
    if (href.startsWith('blob:') || href.startsWith('data:')) {
      const held = blobs.get(href);
      const type = held ? held.type : (href.startsWith('data:') ? href.slice(5, href.indexOf(';')) : '');
      void send(href, 'preview.' + extFor(type), held, true);
    } else if (/^https:/i.test(href)) { location.href = href; }
  };
  const nativeOpen = window.open;
  window.open = function(u) {
    const url = u == null ? '' : String(u);
    if (url !== '' && url !== 'about:blank') { preview(url); return null; }
    const pending = { closed: false, opener: window, focus() {}, blur() {}, close() { this.closed = true; } };
    const go = v => { if (pending.closed) return; pending.closed = true; preview(String(v)); };
    Object.defineProperty(pending, 'location', { get() { return { href: 'about:blank', assign: go, replace: go }; }, set: go });
    return pending;
  };
  // FileSaver consults window.saveAs first. This also avoids its macOS-style
  // iPad WebView fallback (window.open + FileReader navigation).
  window.saveAs = function(blob, name) {
    if (blob instanceof Blob) { void send('', name || blob.name || 'export', blob); return; }
    if (typeof blob === 'string') {
      const a = document.createElement('a'); a.href = blob; a.download = name || 'export'; a.click();
    }
  };
  function intercept(a, event) {
    if (!(a instanceof HTMLAnchorElement) || !a.hasAttribute('download')) return false;
    const href = a.href;
    if (!href.startsWith('blob:') && !href.startsWith('data:')) return false;
    if (event) { event.preventDefault(); event.stopImmediatePropagation(); }
    // Capture synchronously before callers revokeObjectURL immediately after click().
    void send(href, a.download || 'export', blobs.get(href));
    return true;
  }
  const click = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function() { if (!intercept(this)) return click.call(this); };
  const dispatch = HTMLAnchorElement.prototype.dispatchEvent;
  // FileSaver dispatches a non-bubbling MouseEvent on a detached anchor.
  HTMLAnchorElement.prototype.dispatchEvent = function(e) { if (e.type === 'click' && intercept(this, e)) return false; return dispatch.call(this, e); };
  document.addEventListener('click', e => { const a = e.target instanceof Element ? e.target.closest('a') : null; intercept(a, e); }, true);
})();
"""#

// Native-feel layer for the trusted main frame only: no tap flash, no long-press callouts on
// controls, no accidental pinch/auto-zoom, and the colour painted at the top of the page is
// reported so the native status-bar strip always matches it. Reads styles only, never data.
private let shellScript = #"""
(() => {
  if (window !== window.top || location.origin !== 'https://orun-grader.netlify.app') return;
  const root = document.documentElement;
  root.setAttribute('data-native-app', 'ios');
  const style = document.createElement('style');
  style.textContent = 'html{-webkit-tap-highlight-color:transparent}' +
    'a,button,img,svg,nav,[role=button],[role=tab],[role=menuitem]{-webkit-touch-callout:none}' +
    'button,nav,label,[role=button],[role=tab],[role=menuitem],.login-submit,.login-google{-webkit-user-select:none;user-select:none}' +
    'iframe[title="Powered by Netlify"]{display:none!important}';
  (document.head || root).appendChild(style);
  const lockZoom = () => {
    const meta = document.querySelector('meta[name=viewport]');
    if (meta && !/maximum-scale/.test(meta.content)) meta.content += ', maximum-scale=1';
  };
  const handler = window.webkit.messageHandlers.orunChrome;
  const parse = value => {
    const m = /rgba?\(([^)]+)\)/.exec(value || '');
    if (!m) return null;
    const p = m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat);
    return (p.length < 4 || p[3] >= 0.9) ? p.slice(0, 3).map(Math.round) : null;
  };
  const sample = () => {
    for (const y of [2, 14]) {
      let el = document.elementFromPoint(innerWidth / 2, y);
      while (el && el !== root) { const c = parse(getComputedStyle(el).backgroundColor); if (c) return c; el = el.parentElement; }
    }
    return document.body ? parse(getComputedStyle(document.body).backgroundColor) : null;
  };
  let last = '', timer = 0;
  const report = (delay = 80) => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      lockZoom();
      const c = sample();
      if (!c) return;
      const key = c.join(',');
      if (key === last) return;
      last = key;
      handler.postMessage({ r: c[0], g: c[1], b: c[2] });
    }, delay);
  };
  for (const name of ['pushState', 'replaceState']) {
    const original = history[name];
    history[name] = function () { const result = original.apply(this, arguments); report(260); return result; };
  }
  addEventListener('popstate', () => report(260));
  addEventListener('resize', () => report(160));
  addEventListener('scroll', () => report(220), true);
  document.addEventListener('DOMContentLoaded', () => {
    report(0);
    new MutationObserver(() => report(120)).observe(root, { attributes: true, attributeFilter: ['data-theme', 'class'] });
    const app = document.getElementById('app');
    if (app) new MutationObserver(() => report(200)).observe(app, { childList: true });
  });
  addEventListener('load', () => { report(0); setTimeout(() => report(0), 700); });
})();
"""#

private final class ChromeMessageProxy: NSObject, WKScriptMessageHandler {
    weak var owner: WebSession?
    @MainActor func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receiveChrome(message)
    }
}

#if QA_SMOKE
// TEST-ONLY fixture. Compiled solely with -D QA_SMOKE (CI runtime smoke) and only
// injected for the --qa-pronunciation launch argument into the trusted HTTPS main
// frame. It adds a local panel; it never reads, fills, submits or stores site data.
private let qaPronunciationScript = #"""
(() => {
  if (window !== window.top || location.origin !== 'https://orun-grader.netlify.app' || document.getElementById('orun-qa-smoke')) return true;
  const bridge = window.webkit.messageHandlers.orunPronunciation;
  const box = document.createElement('div');
  box.id = 'orun-qa-smoke';
  box.style.cssText = 'position:fixed;left:8px;right:8px;bottom:32px;z-index:2147483647;background:#fff3b0;color:#000;border:2px solid #9a6700;border-radius:8px;padding:8px;font:14px -apple-system,sans-serif;';
  const line = (id, text) => { const p = document.createElement('p'); p.id = id; p.textContent = text; p.style.margin = '3px 0'; box.appendChild(p); return p; };
  line('orun-qa-title', 'QA SMOKE test build only');
  const gate = line('orun-qa-gate', 'QA gate pending');
  const speak = line('orun-qa-speak', 'QA speak idle');
  const invalid = line('orun-qa-invalid', 'QA invalid idle');
  const cancel = line('orun-qa-cancel', 'QA cancel idle');
  // Diagnostic only: which real input events reached the panel (never changes pass criteria).
  const events = line('orun-qa-events', 'QA events none');
  const seen = [];
  for (const type of ['touchstart', 'touchend', 'pointerdown', 'pointerup', 'mousedown', 'click']) box.addEventListener(type, e => {
    seen.push(type + (e.isTrusted ? '' : '(untrusted)')); events.textContent = 'QA events ' + seen.slice(-12).join(',');
  }, true);
  const reason = e => String((e && e.message) || e);
  const button = (label, run) => {
    const b = document.createElement('button'); b.type = 'button'; b.textContent = label;
    b.style.cssText = 'margin:4px;padding:10px 14px;font:15px -apple-system,sans-serif;';
    b.addEventListener('click', e => run(e.isTrusted)); box.appendChild(b);
  };
  button('QA speak hello', trusted => {
    const started = performance.now(); speak.textContent = 'QA speak pending';
    bridge.postMessage({text:'hello', lang:'en-US', rate:0.9}).then(r => {
      speak.textContent = r && r.status === 'finished'
        ? 'QA finished: finished in ' + Math.round(performance.now() - started) + 'ms, trusted click ' + trusted
        : 'QA speak unexpected result ' + JSON.stringify(r);
    }, e => { speak.textContent = 'QA speak failed: ' + reason(e); });
  });
  button('QA invalid language', () => {
    invalid.textContent = 'QA invalid pending';
    bridge.postMessage({text:'hello', lang:'fr-FR', rate:0.9}).then(
      r => { invalid.textContent = 'QA invalid unexpectedly accepted ' + JSON.stringify(r); },
      e => { invalid.textContent = 'QA invalid rejected: ' + reason(e); });
  });
  button('QA cancel speech', () => {
    cancel.textContent = 'QA cancel pending';
    const long = bridge.postMessage({text:'This deliberately long English sentence is cancelled by the native stop request before it can finish speaking.', lang:'en-US', rate:0.9});
    const stop = new Promise(resolve => setTimeout(resolve, 400)).then(() => bridge.postMessage({op:'stop'}));
    Promise.allSettled([long, stop]).then(([a, b]) => {
      const first = a.status === 'rejected' ? 'rejected ' + reason(a.reason) : 'resolved ' + JSON.stringify(a.value);
      const second = b.status === 'fulfilled' ? (b.value && b.value.status) : 'failed ' + reason(b.reason);
      cancel.textContent = 'QA cancel: speak ' + first + '; stop ' + second;
    });
  });
  document.body.appendChild(box);
  // Negative gate check: no user gesture has occurred in this fresh launch, so native must reject.
  bridge.postMessage({text:'hello', lang:'en-US', rate:0.9}).then(
    r => { gate.textContent = 'QA no-gesture unexpectedly accepted ' + JSON.stringify(r); },
    e => { gate.textContent = 'QA no-gesture rejected: ' + reason(e); });
  return true;
})();
"""#
#endif

// Local-only English pronunciation. The synthesizer is retained for the session;
// at most one utterance is pending and its reply is settled exactly once.
@MainActor private final class PronunciationSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var pendingReply: ((Any?, String?) -> Void)?
    override init() { super.init(); synthesizer.delegate = self }
    private func settle(_ result: Any?, _ error: String?) {
        guard let reply = pendingReply else { return }
        pendingReply = nil; current = nil
        reply(result, error)
    }
    func speak(body: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        guard let raw = body["text"] as? String, let lang = body["lang"] as? String, ["en-US", "en-GB"].contains(lang),
              let rate = (body["rate"] as? NSNumber)?.doubleValue, rate.isFinite, rate >= 0.5, rate <= 1.25 else { reply(nil, "Invalid pronunciation request"); return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 300, text.utf8.count <= 1200 else { reply(nil, "Invalid pronunciation text"); return }
        // Reject before touching current playback when no installed English voice exists.
        guard let voice = AVSpeechSynthesisVoice(language: lang) else { reply(nil, "English voice unavailable"); return }
        stop()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = Float(min(max(Double(AVSpeechUtteranceDefaultSpeechRate) * rate, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
        current = utterance; pendingReply = reply
        synthesizer.speak(utterance)
    }
    /// Settles the pending promise as cancelled, then stops audio. Safe to call repeatedly.
    func stop() {
        settle(nil, "Pronunciation cancelled")
        if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        #if QA_SMOKE
        NSLog("QA_SMOKE AVSpeechSynthesizer didFinish")
        #endif
        Task { @MainActor in
            guard self.current === utterance else { return }
            self.settle(["status": "finished"], nil)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.current === utterance { self.settle(nil, "Pronunciation cancelled") } }
    }
    #if QA_SMOKE
    // TEST-ONLY evidence that the real synthesizer delegate fired (not a mocked reply).
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) { NSLog("QA_SMOKE AVSpeechSynthesizer didStart") }
    #endif
}

private final class PronunciationProxy: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: WebSession?
    @MainActor func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard let owner else { replyHandler(nil, "Pronunciation unavailable"); return }
        owner.receivePronunciation(message, reply: replyHandler)
    }
}

@MainActor final class WebSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, ASWebAuthenticationPresentationContextProviding {
    // Native shell state: page-matched status strip, launch splash, slim load indicator.
    @Published var chromeColor: UIColor = Brand.paper
    @Published var chromeIsDark = false
    @Published var showSplash = true
    @Published var progress: Double = 0
    @Published var progressVisible = false
    @Published var signingIn = false
    private let chromeProxy = ChromeMessageProxy()
    private var progressObservation: NSKeyValueObservation?
    private var splashDeadline: Timer?
    private var authSession: ASWebAuthenticationSession?
    private let pathMonitor = NWPathMonitor()
    @Published var printSource: WebPrintSource?
    private var printPopup: WKWebView?
    private var lastTrustedGesture: Date?
    private var hasRecentTrustedGesture: Bool {
        guard let date = lastTrustedGesture else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= 0 && age < 120
    }
    private var popupCreatedAt: Date?
    private var popupTimeout: Timer?
    @Published var exportFile: WebExportFile?
    @Published var exportError: String?
    @Published var exporting = false
    private let exportProxy = ExportMessageProxy()
    private let pronunciationProxy = PronunciationProxy()
    private let speaker = PronunciationSpeaker()
    private var exportDirectory: URL?
    private var exportIsPreview = false
    private var previewSource: PreviewSource?
    private var exportDestination: URL?
    private var exportBytes = Data()
    private var expectedBytes = 0
    private var activeDownload: WKDownload?
    private var downloadProgress: NSKeyValueObservation?
    private var exportTimeout: Timer?
    @Published var failure: String?
    @Published var loading = true
    @Published var externalURL: URL?
    let webView: WKWebView
    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        // Async teacher exports may outlive WebKit activation. Every popup path
        // below still requires the exact mainframe creator and native gesture TTL.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        configuration.applicationNameForUserAgent = "Mobile/15E148 OrunGraderApp/\(version)"
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        exportProxy.owner = self
        pronunciationProxy.owner = self
        chromeProxy.owner = self
        configuration.userContentController.add(chromeProxy, contentWorld: .page, name: "orunChrome")
        configuration.userContentController.addUserScript(WKUserScript(source: shellScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView.isOpaque = false
        webView.backgroundColor = Brand.paper
        webView.scrollView.backgroundColor = Brand.paper
        webView.underPageBackgroundColor = Brand.paper
        webView.allowsLinkPreview = false
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in
            let value = web.estimatedProgress
            Task { @MainActor in self?.updateProgress(value) }
        }
        splashDeadline = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.hideSplash() }
        }
        // When the connection returns while the offline screen is up, reopen automatically.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.failure != nil else { return }
                self.load()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "orungrader.network"))
        configuration.userContentController.addScriptMessageHandler(pronunciationProxy, contentWorld: .page, name: "orunPronunciation")
        configuration.userContentController.addScriptMessageHandler(exportProxy, contentWorld: .page, name: "orunExport")
        configuration.userContentController.addUserScript(WKUserScript(source: exportScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        load()
    }
    func load() {
        speaker.stop()
        cancelExport()
        failure = nil; loading = true
        progressVisible = !showSplash
        webView.load(URLRequest(url: URL(string: "https://orun-grader.netlify.app/")!))
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        speaker.stop()
        if !showSplash { progressVisible = true }
    }
    private func updateProgress(_ value: Double) {
        progress = max(0.08, min(1, value))
        if value >= 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.webView.estimatedProgress >= 1 else { return }
                self.progressVisible = false
            }
        } else if !showSplash && webView.isLoading {
            progressVisible = true
        }
    }
    func hideSplash() {
        splashDeadline?.invalidate(); splashDeadline = nil
        if showSplash { showSplash = false }
    }
    fileprivate func receiveChrome(_ message: WKScriptMessage) {
        guard message.name == "orunChrome", message.webView === webView, trustedFrame(message.frameInfo),
              let body = message.body as? [String: Any],
              let r = (body["r"] as? NSNumber)?.doubleValue, let g = (body["g"] as? NSNumber)?.doubleValue,
              let b = (body["b"] as? NSNumber)?.doubleValue,
              [r, g, b].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 255 }) else { return }
        let color = UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
        chromeColor = color
        chromeIsDark = (0.299 * r + 0.587 * g + 0.114 * b) / 255 < 0.6
        webView.underPageBackgroundColor = color
    }

    // MARK: Native Google sign-in
    private func beginNativeSignIn(_ url: URL) {
        guard authSession == nil, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        var items = components.queryItems ?? []
        let requested = items.first(where: { $0.name == "redirect_to" })?.value.flatMap(URL.init(string:))
        let returnURL = requested.flatMap { ExportPolicy.trusted($0) ? $0 : nil } ?? URL(string: "https://orun-grader.netlify.app/")!
        items.removeAll { $0.name == "redirect_to" }
        items.append(URLQueryItem(name: "redirect_to", value: NativeAuth.callback))
        components.queryItems = items
        guard let authURL = components.url, NativeAuth.isAuthorize(authURL) else { return }
        let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: NativeAuth.scheme) { [weak self] callback, error in
            Task { @MainActor in self?.finishNativeSignIn(callback: callback, error: error, returnURL: returnURL) }
        }
        session.presentationContextProvider = self
        // Ephemeral: no "wants to use … to sign in" interruption and no shared Safari cookies.
        session.prefersEphemeralWebBrowserSession = true
        authSession = session
        signingIn = true
        if !session.start() {
            authSession = nil; signingIn = false
            webView.reload()
        }
    }
    private func finishNativeSignIn(callback: URL?, error: Error?, returnURL: URL) {
        authSession = nil; signingIn = false
        guard error == nil, let callback, NativeAuth.isCallback(callback),
              var target = URLComponents(url: returnURL, resolvingAgainstBaseURL: false),
              let result = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            // Cancelled or failed: reload the login page so its button is ready again.
            if ExportPolicy.trusted(webView.url) { webView.reload() } else { load() }
            return
        }
        // A distinct query forces a full document load: a fragment-only change on the same page
        // would not run the web client's session detection.
        var query = target.queryItems ?? []
        query.removeAll { $0.name == "app_signin" || $0.name == "code" }
        query.append(URLQueryItem(name: "app_signin", value: "1"))
        if let code = result.queryItems?.first(where: { $0.name == "code" })?.value { query.append(URLQueryItem(name: "code", value: code)) }
        target.queryItems = query
        target.percentEncodedFragment = nil
        if let fragment = result.percentEncodedFragment, !fragment.isEmpty {
            target.percentEncodedFragment = fragment
        } else if let failure = result.queryItems?.filter({ $0.name.hasPrefix("error") }), !failure.isEmpty {
            var errorParts = URLComponents(); errorParts.queryItems = failure
            target.percentEncodedFragment = errorParts.percentEncodedQuery
        }
        guard let url = target.url, ExportPolicy.trusted(url) else { load(); return }
        progressVisible = true
        webView.load(URLRequest(url: url))
    }
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            if let window = webView.window { return window }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first.map { UIWindow(windowScene: $0) } ?? UIWindow()
        }
    }
    func stopPronunciation() { speaker.stop() }
    fileprivate func receivePronunciation(_ message: WKScriptMessage, reply: @escaping (Any?, String?) -> Void) {
        guard message.name == "orunPronunciation", message.webView === webView, trustedFrame(message.frameInfo), let body = message.body as? [String: Any] else { reply(nil, "Not allowed"); return }
        // Stopping needs no user gesture, only the trusted main frame checked above.
        if body["op"] as? String == "stop" { speaker.stop(); reply(["status": "stopped"], nil); return }
        guard hasRecentTrustedGesture else { reply(nil, "Not allowed"); return }
        speaker.speak(body: body, reply: reply)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        if webView === self.webView, showSplash {
            // Give the single-page app a beat to paint its first screen under the splash.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.hideSplash() }
        }
        #if QA_SMOKE
        if webView === self.webView, ProcessInfo.processInfo.arguments.contains("--qa-pronunciation"), ExportPolicy.trusted(webView.url) {
            webView.evaluateJavaScript(qaPronunciationScript, completionHandler: nil)
        }
        #endif
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    private func fail(_ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled, !((error as NSError).domain == "WebKitErrorDomain" && (error as NSError).code == 102) else { return }
        loading = false; progressVisible = false
        chromeColor = Brand.paper; chromeIsDark = false
        failure = "인터넷 연결을 확인한 뒤 다시 시도해 주세요."
        hideSplash()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        speaker.stop()
        cancelExport()
        loading = false; progressVisible = false
        chromeColor = Brand.paper; chromeIsDark = false
        failure = "화면을 다시 불러와야 해요. 아래 버튼을 눌러 주세요."
        hideSplash()
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if webView === printPopup {
            decisionHandler(url.absoluteString == "about:blank" ? .allow : .cancel)
            return
        }
        if webView === self.webView, NativeAuth.isAuthorize(url) {
            decisionHandler(.cancel)
            if trustedFrame(action.sourceFrame) { beginNativeSignIn(url) }
            return
        }
        if action.targetFrame == nil {
            guard webView === self.webView, trustedFrame(action.sourceFrame), hasRecentTrustedGesture else { decisionHandler(.cancel); return }
        }
        if ExportPolicy.trusted(url) {
            if action.shouldPerformDownload {
                guard trustedFrame(action.sourceFrame) else { decisionHandler(.cancel); return }
                decisionHandler(.download)
            } else { decisionHandler(.allow) }
            return
        }
        if url.absoluteString == "about:blank" { decisionHandler(.allow); return }
        if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
        if ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
            externalURL = url
        } else if ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
            UIApplication.shared.open(url)
        }
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard webView === self.webView, trustedFrame(action.sourceFrame), hasRecentTrustedGesture else { return nil }
        if let url = action.request.url, NativeAuth.isAuthorize(url) { beginNativeSignIn(url); return nil }
        if action.request.url?.absoluteString == "about:blank", trustedFrame(action.sourceFrame), printPopup == nil, printSource == nil, !exporting, exportFile == nil {
            // One ephemeral blank popup, inherited from the exact HTTPS creator.
            // Native code accepts only its existing formatter, never supplied HTML or URLs.
            let popupContent = WKUserContentController()
            popupContent.addScriptMessageHandler(exportProxy, contentWorld: .page, name: "orunExport")
            popupContent.addUserScript(WKUserScript(source: "window.print = function() { if (document.documentElement.outerHTML.length > 26214400) { window.webkit.messageHandlers.orunExport.postMessage({op:'error'}).catch(function() {}); return; } window.webkit.messageHandlers.orunExport.postMessage({op:'print'}).catch(function() {}); }; window.close = function() {};", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            configuration.userContentController = popupContent
            let popup = WKWebView(frame: CGRect(x: 0, y: 0, width: 794, height: 1123), configuration: configuration)
            popup.navigationDelegate = self; popup.uiDelegate = self
            printPopup = popup; popupCreatedAt = Date()
            popupTimeout?.invalidate()
            popupTimeout = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
                Task { @MainActor in guard let self, self.printSource == nil else { return }; self.finishPrinting() }
            }
            return popup
        }
        if let url = action.request.url, ExportPolicy.trusted(url), trustedFrame(action.sourceFrame) { webView.load(action.request) }
        else if let url = action.request.url, ["https", "http"].contains(url.scheme ?? "") { externalURL = url }
        return nil
    }
    private func trustedFrame(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame && frame.securityOrigin.protocol == "https" && frame.securityOrigin.host == "orun-grader.netlify.app" && [0,443].contains(frame.securityOrigin.port) && ExportPolicy.trusted(webView.url)
    }
    func finishPrinting() { popupTimeout?.invalidate(); popupTimeout = nil; printSource = nil; printPopup?.stopLoading(); printPopup = nil; popupCreatedAt = nil }
    func cancelExport() {
        finishPrinting()
        lastTrustedGesture = nil
        exportTimeout?.invalidate(); exportTimeout = nil
        downloadProgress = nil
        activeDownload?.cancel { _ in }; activeDownload = nil
        exportBytes = Data(); expectedBytes = 0; exporting = false
        if let directory = exportDirectory { try? FileManager.default.removeItem(at: directory) }
        exportDirectory = nil; exportDestination = nil; exportFile = nil; exportIsPreview = false
    }
    private func exportFailed() {
        cancelExport()
        exportError = "파일을 열지 못했어요. PDF, Excel, CSV, 사진 파일(최대 25MB)만 지원해요. 연결과 파일 크기를 확인하고 다시 시도해 주세요."
    }
    private func beginExport(name: String, mime: String) throws -> URL {
        guard !exporting, printSource == nil, exportFile == nil, externalURL == nil, let safeName = ExportPolicy.filename(name, mime: mime) else { throw CocoaError(.fileWriteInvalidFileName) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OrunExport-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        exportDirectory = directory
        let destination = directory.appendingPathComponent(safeName, isDirectory: false)
        exportDestination = destination; exporting = true
        exportTimeout = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.exportFailed() }
        }
        return destination
    }
    private func completeExport() throws {
        guard let destination = exportDestination else { throw CocoaError(.fileNoSuchFile) }
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let count = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard count > 0, count <= ExportPolicy.limit else { throw CocoaError(.fileReadTooLarge) }
        let handle = try FileHandle(forReadingFrom: destination)
        defer { try? handle.close() }
        let ext = destination.pathExtension
        let header = try handle.read(upToCount: ext == "csv" ? ExportPolicy.limit : 8) ?? Data()
        guard ExportPolicy.validHeader(header, ext: ext) else { throw CocoaError(.fileReadCorruptFile) }
        exportTimeout?.invalidate(); exportTimeout = nil; downloadProgress = nil; activeDownload = nil
        exportBytes = Data(); expectedBytes = 0; exporting = false; loading = false
        if exportIsPreview { presentPreview(destination); return }
        exportFile = WebExportFile(url: destination)
    }
    private func presentPreview(_ url: URL) {
        exportIsPreview = false
        let source = PreviewSource(url: url) { [weak self] in
            Task { @MainActor in self?.previewSource = nil; self?.cancelExport() }
        }
        let controller = QLPreviewController()
        controller.dataSource = source; controller.delegate = source
        previewSource = source
        var top = webView.window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let presenter = top else { previewSource = nil; cancelExport(); return }
        presenter.present(controller, animated: true)
    }
    fileprivate func receiveExport(_ message: WKScriptMessage, reply: @escaping (Any?, String?) -> Void) {
        guard message.name == "orunExport", trustedFrame(message.frameInfo), let body = message.body as? [String: Any], let op = body["op"] as? String else { reply(nil, "Not allowed"); return }
        guard message.webView === webView || (["print", "error"].contains(op) && message.webView === printPopup) else { reply(nil, "Not allowed"); return }
        do {
            switch op {
            case "gesture":
                guard message.webView === webView else { throw CocoaError(.fileReadNoPermission) }
                lastTrustedGesture = Date()
            case "print":
                guard hasRecentTrustedGesture, !exporting, exportFile == nil, printSource == nil, externalURL == nil, let source = message.webView else { throw CocoaError(.fileWriteUnknown) }
                if source === printPopup {
                    guard let created = popupCreatedAt, Date().timeIntervalSince(created) < 120 else { throw CocoaError(.fileReadNoPermission) }
                } else if source !== webView { throw CocoaError(.fileReadNoPermission) }
                lastTrustedGesture = nil // One print per recorded user interaction.
                popupTimeout?.invalidate(); popupTimeout = nil
                printSource = WebPrintSource(webView: source)
            case "begin":
                guard let name = body["name"] as? String, name.utf8.count <= 1024, let mime = body["mime"] as? String, mime.count <= 200, let size = body["size"] as? Int, size > 0, size <= ExportPolicy.limit else { throw CocoaError(.fileReadTooLarge) }
                _ = try beginExport(name: name, mime: mime)
                exportIsPreview = (body["preview"] as? Bool) == true
                expectedBytes = size; exportBytes = Data()
            case "chunk":
                guard exporting, activeDownload == nil, expectedBytes > 0, let encoded = body["data"] as? String, encoded.utf8.count <= 262144, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, exportBytes.count + bytes.count <= expectedBytes else { throw CocoaError(.fileReadCorruptFile) }
                exportBytes.append(bytes)
            case "end":
                guard exporting, activeDownload == nil, let destination = exportDestination, expectedBytes > 0, exportBytes.count == expectedBytes else { throw CocoaError(.fileReadCorruptFile) }
                try exportBytes.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try completeExport()
            default: throw CocoaError(.fileReadCorruptFile)
            }
            reply(["ok": true], nil)
        } catch { exportFailed(); reply(nil, "Export rejected") }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") == true
        if attachment || !response.canShowMIMEType {
            guard response.isForMainFrame, ExportPolicy.trusted(webView.url), ExportPolicy.trusted(response.response.url) else { decisionHandler(.cancel); return }
            decisionHandler(.download)
        } else { decisionHandler(.allow) }
    }
    private func attachDownload(_ download: WKDownload) {
        guard activeDownload == nil, !exporting, exportFile == nil, ExportPolicy.trusted(download.originalRequest?.url), ExportPolicy.trusted(webView.url) else { download.cancel { _ in }; exportError = "파일 내보내기를 시작하지 못했어요. 기존 내보내기를 닫고 다시 시도해 주세요."; return }
        activeDownload = download; download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { attachDownload(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { attachDownload(download) }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard download === activeDownload, ExportPolicy.trusted(response.url), response.expectedContentLength > 0, response.expectedContentLength <= ExportPolicy.limit,
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { completionHandler(nil); exportFailed(); return }
        do {
            let destination = try beginExport(name: suggestedFilename, mime: response.mimeType ?? "")
            downloadProgress = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self, weak download] progress, _ in
                let exceeded = progress.completedUnitCount > ExportPolicy.limit
                if exceeded { Task { @MainActor in guard let self, self.activeDownload === download else { return }; self.exportFailed() } }
            }
            completionHandler(destination)
        } catch { completionHandler(nil); exportFailed() }
    }
    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        let allowed = ExportPolicy.trusted(request.url)
        decisionHandler(allowed ? .allow : .cancel)
        if !allowed { exportFailed() }
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard download === activeDownload else { return }
        do { try completeExport() } catch { exportFailed() }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard download === activeDownload else { return }
        exportFailed()
    }
}

struct EmbeddedWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
struct BrowserSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
struct WebStudyView: View {
    @ObservedObject var session: WebSession
    var body: some View {
        ZStack(alignment: .top) {
            if let failure = session.failure {
                OfflineStateView(message: failure) { session.load() }
                    .transition(.opacity)
            } else {
                // Full-bleed below the status strip; the page itself pads for the home indicator
                // (env(safe-area-inset-bottom)) and WebKit handles the keyboard natively.
                EmbeddedWebView(webView: session.webView)
                    .ignoresSafeArea(edges: .bottom)
            }
            LoadingLine(progress: session.progress)
                .opacity(session.progressVisible ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: session.progressVisible)
                .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.3), value: session.failure)
        .onDisappear { session.stopPronunciation() }
        .overlay(alignment: .bottom) {
            if session.exporting {
                HStack(spacing: 10) {
                    ProgressView().tint(Color(uiColor: Brand.action))
                    Text("파일 준비 중…").font(.system(size: 15, weight: .semibold))
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
                .padding(.bottom, 28)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: session.exporting)
        .alert("파일 내보내기", isPresented: Binding(get: { session.exportError != nil }, set: { if !$0 { session.exportError = nil } })) { Button("확인") { session.exportError = nil } } message: { Text(session.exportError ?? "") }
        .sheet(item: $session.printSource, onDismiss: { session.finishPrinting() }) { source in WebPrintSheet(source: source, finished: { session.printSource = nil }) }
        .sheet(item: $session.exportFile, onDismiss: { session.cancelExport() }) { file in WebExportSheet(url: file.url) }
        .sheet(isPresented: Binding(get: { session.externalURL != nil }, set: { if !$0 { session.externalURL = nil } })) {
            if let url = session.externalURL { BrowserSheet(url: url).ignoresSafeArea() }
        }
    }
}

/// Slim beam-yellow load indicator under the status strip (visible on light and navy pages).
struct LoadingLine: View {
    let progress: Double
    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(Color(uiColor: Brand.beam))
                .frame(width: max(24, proxy.size.width * progress), height: 2.5)
                .shadow(color: Color(uiColor: Brand.beam).opacity(0.6), radius: 3)
                .animation(.easeOut(duration: 0.3), value: progress)
        }
        .frame(height: 3)
    }
}

/// Branded connection-problem state instead of a generic system placeholder.
struct OfflineStateView: View {
    let message: String
    let retry: () -> Void
    var body: some View {
        ZStack {
            Color(uiColor: Brand.paper).ignoresSafeArea()
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(Color(uiColor: Brand.navy)).frame(width: 96, height: 96)
                    Image("LaunchLogo").resizable().scaledToFit().frame(width: 74, height: 74)
                }
                .padding(.bottom, 28)
                Text("연결할 수 없어요")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Color(uiColor: Brand.ink))
                Text(message)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(uiColor: Brand.ink).opacity(0.62))
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .padding(.horizontal, 36)
                Button(action: retry) {
                    Label("다시 시도", systemImage: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(minWidth: 180, minHeight: 52)
                        .padding(.horizontal, 8)
                        .background(Color(uiColor: Brand.action), in: Capsule())
                        .shadow(color: Color(uiColor: Brand.action).opacity(0.35), radius: 10, y: 5)
                }
                .padding(.top, 30)
                .accessibilityLabel("채점 화면 다시 열기")
            }
            .frame(maxWidth: 420)
        }
    }
}
