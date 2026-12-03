import AppKit
import KoreCore
import SwiftUI
import WebKit

/// HTML files in a web view with no chrome (look §2): the page keeps its own colours, it may
/// read files in the folder and nothing from the network, and its links are `SafeOpen`'s, after
/// a real click in it. Its scripts don't run until the owner asks, for that file (as VS Code
/// shows a page: the file audit's H1). The web view stays with its tab while the tab hides (`KeptPages`), so the page comes
/// back as it was left.
enum HTMLRenderer: FileRenderer {
    static let id = "html"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { ["html", "htm", "xhtml"].contains(file.ext) }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(HTMLView(file: file, context: context))
    }

    /// What a page may read: the window's folder, or only itself when it's outside it (a page a
    /// chat linked to: its own folder may be the home folder; the file audit's L8).
    static func readable(page url: URL, folder: URL) -> URL {
        SafeOpen.inside(url, folder) ? folder : url
    }
}

/// SVG files in the image viewer, as vectors that animate, fitted inside the margin up or down;
/// one that can't be measured at a default size, never as a page (its scripts never run).
enum SVGRenderer: FileRenderer {
    static let id = "svg"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { file.ext == "svg" }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(SVGView(file: file, context: context))
    }
}

// MARK: - HTML

private struct HTMLView: View {
    let file: FileInfo
    let context: RendererContext
    @StateObject private var blocked = Local(false)
    @StateObject private var hasScripts = Local(false)
    /// Bumps when the owner runs the page's scripts (`PageScripts` holds which files).
    @StateObject private var allowed = Local(0)
    @StateObject private var rules = Local<WKContentRuleList?>(OfflineRules.compiled)

    var body: some View {
        let page = context.memory.state { WebPageState() }
        let run = PageScripts.on(file.url)
        VStack(spacing: 0) {
            if blocked.value || page.blocked {
                RendererNotice(message: "Remote content was blocked.", point: Theme.secondary)
            }
            if !run, hasScripts.value {
                RendererNotice(message: "Scripts are off in this page.", point: Theme.secondary, action: ("Run scripts", {
                    PageScripts.allow(file.url)
                    allowed.value += 1
                }))
            }
            if file.size > Limit.renderBytes {
                RendererState.tooLarge(file, context: context)
            } else if let rules = rules.value {
                let (follow, base) = (context.follow, file.url.deletingLastPathComponent())
                WebPage(
                    page: page, url: file.url, folder: context.folder, rules: rules, reloadToken: context.reloadToken, scripts: run,
                    follow: { follow($0, base) }, blocked: { blocked.value = true })
            } else {
                RendererLoading()
            }
        }
        .task {
            if rules.value == nil { rules.value = await OfflineRules.shared() }
            RenderTiming.ready(HTMLRenderer.id)
        }
        // Whether the page has scripts of its own, from its text (with them off, WebKit's page
        // shows none), read once a version, off the main actor.
        .task(id: context.reloadToken) {
            guard file.size <= Limit.renderBytes else { return }
            let url = file.url
            hasScripts.value = await Task.detached { (try? Data(contentsOf: url)).map(PageScripts.has) ?? false }.value
        }
        .rendererKeys { key, flags, _ in PageZoom.keys(key, flags, page.view) }
    }
}

/// ⌘= ⌘- ⌘0 zoom a web page (its magnification, as a pinch does) instead of the app's text, in
/// the app zoom's steps and range. A pinch past the range isn't pulled back by the next step.
@MainActor enum PageZoom {
    static func keys(_ key: String, _ flags: NSEvent.ModifierFlags, _ view: WKWebView?) -> Bool {
        guard let view, flags.contains(.command), flags.subtracting(.shift) == .command else { return false }
        let now = view.magnification
        let next: CGFloat
        switch key {
        case "=", "+": next = max(now, min(now + Zoom.step, Zoom.range.upperBound))
        case "-": next = min(now, max(now - Zoom.step, Zoom.range.lowerBound))
        case "0": next = 1
        default: return false
        }
        if next != now { view.setMagnification(next, centeredAt: NSPoint(x: view.bounds.midX, y: view.bounds.midY)) }
        return true
    }
}

/// The HTML files whose scripts run, by real path: those the owner said to run, until Kore quits.
@MainActor enum PageScripts {
    private static var allowed: Set<String> = []

    static func on(_ file: URL) -> Bool { allowed.contains(realPath(file.path)) }

    /// A page's text has script in it: a `<script>`, an `on…=` handler, a `javascript:` link.
    nonisolated static func has(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        return text.range(of: #"<script\b|\son[a-z]+\s*=|javascript:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func allow(_ file: URL) {
        allowed.insert(realPath(file.path))
        UILog.event("html-scripts-on")
    }
}

/// A page's web view that knows when the owner last clicked in it (or pressed ↩ or space on a
/// link): a page's script can click a link of its own, which WebKit reports as clicked.
final class GestureWebView: WKWebView {
    private var gesture: ContinuousClock.Instant?

    override func mouseUp(with event: NSEvent) {
        gesture = .now
        super.mouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if ["\r", " "].contains(event.charactersIgnoringModifiers ?? "") { gesture = .now }
        super.keyDown(with: event)
    }

    /// A click made just now, used once: one link per click.
    func takeGesture() -> Bool {
        defer { gesture = nil }
        guard let gesture else { return false }
        return ContinuousClock.now - gesture < .seconds(1)
    }

    /// Storylines: a click in the page, as the pointer's would be.
    fileprivate func storyClicked() { gesture = .now }
}

/// Blocks every load that isn't a file: the page can't reach the network.
@MainActor enum OfflineRules {
    private(set) static var compiled: WKContentRuleList?

    static func shared() async -> WKContentRuleList? {
        if let compiled { return compiled }
        let rules = """
            [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
             {"trigger": {"url-filter": "^file:"}, "action": {"type": "ignore-previous-rules"}},
             {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}},
             {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
             {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}}]
            """
        let list = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "dev.kore.offline", encodedContentRuleList: rules)
        compiled = list
        return list
    }
}

/// The web views of the HTML tabs shown last, kept while their tabs hide, so a page comes back
/// with its scroll, zoom, anchor, form and script state. Each holds a web content process (a
/// plain page's is about 12 MB while hidden, 20 to 30 MB on screen), so past `limit` the one
/// unseen longest is let go and keeps only where it was, to go back to when it loads again.
@MainActor package enum KeptPages {
    package static let limit = 4
    private static var recent: [Weak] = []

    private struct Weak {
        weak var page: WebPageState?
    }

    /// The page shows: the most recent now.
    static func use(_ page: WebPageState) {
        if recent.last?.page === page { return }
        recent.removeAll { $0.page == nil || $0.page === page }
        recent.append(Weak(page: page))
        // The page being shown has not joined its container yet. It must survive even
        // when every older page is still mounted (including one in another window).
        while recent.count > limit,
            let index = recent.firstIndex(where: { $0.page !== page && $0.page?.onScreen == false })
        {
            recent.remove(at: index).page?.release()
        }
    }
}

/// An HTML tab's page, kept with the tab: its web view while it's among `KeptPages`, else where
/// it was, so a new web view goes back there once the page loads.
@MainActor final class WebPageState {
    fileprivate private(set) var view: WKWebView?
    fileprivate let delegate = WebPage.Delegate()
    private var loaded: (url: URL, token: Int, scripts: Bool)?
    /// Where to go once the page loads: the page as it was before a reload, or before its web
    /// view was let go.
    fileprivate var restore: Place?
    /// The page asked for something remote (the notice).
    var blocked = false

    fileprivate struct Place {
        var url: URL?
        var scroll: CGPoint
        var magnification: CGFloat
    }

    init() { delegate.state = self }

    var onScreen: Bool { view?.window != nil }

    /// The web view for the page, made or kept, and loaded when it's new or the file changed.
    fileprivate func show(_ page: WebPage) -> WKWebView {
        delegate.update(page)
        let view = self.view ?? make(page)
        KeptPages.use(self)
        if loaded?.url != page.url || loaded?.token != page.reloadToken || loaded?.scripts != page.scripts {
            let changed = loaded?.url == page.url
            loaded = (page.url, page.reloadToken, page.scripts)
            if changed {
                // The file changed on disk: the new page, at the same place.
                let magnification = view.magnification
                view.evaluateJavaScript(Self.whereScript) { [weak self, weak view] result, _ in
                    guard let self, let view, self.view === view else { return }
                    self.restore = Place(url: nil, scroll: Self.point(result), magnification: magnification)
                    Self.load(view, page.url, readable: page.readable)
                }
            } else {
                // The page's anchor too, when its web view was let go on it.
                let url = restore?.url.flatMap { $0.path == page.url.path ? $0 : nil } ?? page.url
                Self.load(view, url, readable: page.readable)
            }
        }
        return view
    }

    private func make(_ page: WebPage) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // A private store: nothing the page keeps outlives the tab.
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(page.rules)
        // Kore's probe runs in a world of Kore's own, beside the page's: it runs with the page's
        // scripts off, and the page can't reach it or its messages.
        configuration.userContentController.add(delegate, contentWorld: .defaultClient, name: "kore")
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPage.remoteProbe, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // WebRTC reaches the network past the offline rules (STUN, TURN: the file audit's N1):
        // gone from every frame before any script of the page's can run, when its scripts do.
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPage.noPeers, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // No script of the page's own until the owner runs them (each load says, `Delegate`).
        configuration.defaultWebpagePreferences.allowsContentJavaScript = page.scripts
        let view = GestureWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = delegate
        view.allowsMagnification = true
        view.autoresizingMask = [.width, .height]
        self.view = view
        return view
    }

    /// The page loaded: back to where it was.
    fileprivate func finished(_ view: WKWebView) {
        guard let place = restore, view === self.view else { return }
        restore = nil
        if place.magnification != 1 { view.magnification = place.magnification }
        view.evaluateJavaScript("window.scrollTo(\(place.scroll.x), \(place.scroll.y))")
    }

    /// Lets the web view go, keeping where its page was.
    fileprivate func release() {
        guard let view else { return }
        self.view = nil
        loaded = nil
        let (url, magnification) = (view.url, view.magnification)
        view.evaluateJavaScript(Self.whereScript) { [weak self] result, _ in
            if let self, self.view == nil { self.restore = Place(url: url, scroll: Self.point(result), magnification: magnification) }
            view.configuration.userContentController.removeAllScriptMessageHandlers()
            view.stopLoading()
        }
    }

    /// Loads the page from its file. A page that names no encoding is loaded as its bytes read
    /// as UTF-8, at the same URL, as WebKit would read the file as Latin-1 ("›" as "â€º"); a
    /// page that names one is loaded as the file. The file load goes first either way: it's what
    /// lets the page read the folder (its scripts, styles and images), and the bytes replace it.
    private static func load(_ view: WKWebView, _ url: URL, readable: URL) {
        view.loadFileURL(url, allowingReadAccessTo: readable)
        let file = URL(fileURLWithPath: url.path)
        // Read off the main actor, and only up to the page limit.
        Task { @MainActor [weak view] in
            let data = await FileBytes.off { namesEncoding(file) ? nil : FileBytes.read(file, cap: Limit.renderBytes) }
            guard let data, let view else { return }
            view.load(data, mimeType: "text/html", characterEncodingName: "utf-8", baseURL: url)
        }
    }

    /// The file's start declares its encoding: a byte order mark, a `charset` (meta tag) or an
    /// XML declaration's `encoding`. The HTML spec's prescan reads the first 1024 bytes.
    /// Off the main actor: the head is read without blocking (a FIFO is refused, `FileBytes`).
    nonisolated static func namesEncoding(_ url: URL) -> Bool {
        guard let head = FileBytes.head(url, 1024) else { return true }
        if head.starts(with: [0xEF, 0xBB, 0xBF]) || head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) { return true }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return text.contains("charset") || (text.hasPrefix("<?xml") && text.contains("encoding="))
    }

    /// The page's magnification, for storylines; nil while no web view shows it.
    var storyMagnification: Double? { view.map { Double($0.magnification) } }

    private static let whereScript = "[window.scrollX, window.scrollY]"

    private static func point(_ result: Any?) -> CGPoint {
        guard let numbers = result as? [NSNumber], numbers.count == 2 else { return .zero }
        return CGPoint(x: numbers[0].doubleValue, y: numbers[1].doubleValue)
    }

    /// Storylines: `selector`'s element clicked, as the owner's click on it would (with
    /// `real`), or as a script of the page's would.
    func storyClick(_ selector: String, real: Bool) async {
        guard let view = view as? GestureWebView, view.window != nil else { return }
        if real { view.storyClicked() }
        let quoted = String(data: try! JSONEncoder().encode(selector), encoding: .utf8)!
        _ = try? await view.evaluateJavaScript("document.querySelector(\(quoted)).click(); 1")
    }

    /// A script's number answer from the page while it shows, for storylines.
    func storyNumber(_ script: String) async -> Double? {
        guard let view, view.window != nil else { return nil }
        return (try? await view.evaluateJavaScript(script) as? NSNumber)?.doubleValue
    }
}

private struct WebPage: NSViewRepresentable {
    let page: WebPageState
    let url: URL
    let folder: URL
    let rules: WKContentRuleList
    let reloadToken: Int
    /// Its own scripts run.
    let scripts: Bool
    let follow: (URL) -> Void
    let blocked: () -> Void

    var readable: URL { HTMLRenderer.readable(page: url, folder: folder) }

    /// The kept web view goes into a container of the tab's own, as the editor's text does.
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        place(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) { place(in: container) }

    /// The tab hid: its web view comes out of the window and stays with the tab, holding
    /// nothing of the window's (its actions hold the workspace, which holds the tab).
    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for view in container.subviews {
            (view as? WKWebView).flatMap { $0.navigationDelegate as? Delegate }?.detach()
            view.removeFromSuperview()
        }
    }

    private func place(in container: NSView) {
        let view = page.show(self)
        guard view.superview !== container else { return }
        view.removeFromSuperview()
        view.frame = container.bounds
        container.addSubview(view)
    }

    /// WebRTC's constructors, undefined and fixed in place in the page's world.
    static let noPeers = """
        (() => {
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCIceCandidate',
                              'RTCSessionDescription', 'RTCRtpSender', 'RTCRtpReceiver', 'RTCRtpTransceiver', 'RTCIceTransport',
                              'RTCDtlsTransport', 'RTCSctpTransport', 'RTCCertificate']) {
            try { Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false }); } catch (_) {}
          }
        })();
        """

    /// Tells Kore when the page asked for anything remote (the rules already blocked it).
    static let remoteProbe = """
        (() => {
          const remote = /^(https?:)?\\/\\//i;
          const asked = [...document.querySelectorAll('[src],[srcset],link[href],[poster],object[data]')].some(e =>
            ['src','srcset','href','poster','data'].some(a => remote.test((e.getAttribute(a) || '').trim())));
          const styled = [...document.styleSheets].some(s => { try { return [...s.cssRules].some(r => /url\\(\\s*['"]?(https?:)?\\/\\//i.test(r.cssText)); } catch (_) { return false; } });
          if (asked || styled || /@import\\s+(url\\()?\\s*['"]?https?:/i.test(document.documentElement.innerHTML)) {
            window.webkit.messageHandlers.kore.postMessage('remote');
          }
        })();
        """

    final class Delegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var state: WebPageState?
        private var page: URL?
        private var scripts = false
        private var follow: (URL) -> Void = { _ in }
        private var blocked: () -> Void = {}

        @MainActor func update(_ view: WebPage) {
            page = view.url
            scripts = view.scripts
            follow = view.follow
            blocked = view.blocked
        }

        func detach() {
            follow = { _ in }
            blocked = {}
        }

        /// KORE_WEB_SNAPSHOT=<png>: the page as WebKit drew it, once loaded (the window snapshot
        /// can't see into the web view's process).
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated { state?.finished(webView) }
            guard let path = ProcessInfo.processInfo.environment["KORE_WEB_SNAPSHOT"] else { return }
            MainActor.assumeIsolated {
                webView.takeSnapshot(with: nil) { image, _ in
                    guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                state?.blocked = true
                blocked()
            }
        }

        /// The page itself loads, its scripts on only when the owner ran them; an anchor in it
        /// goes there; a link is `SafeOpen`'s, only right after a real click in the page (a
        /// script's own click opens nothing), and the page stays put.
        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            MainActor.assumeIsolated {
                preferences.allowsContentJavaScript = scripts
                guard action.navigationType == .linkActivated, let target = action.request.url else {
                    return decisionHandler(.allow, preferences)
                }
                if target.isFileURL, target.path == page?.path { return decisionHandler(.allow, preferences) }
                if (webView as? GestureWebView)?.takeGesture() == true {
                    follow(target)
                } else {
                    UILog.event("html-link-no-click")
                }
                decisionHandler(.cancel, preferences)
            }
        }
    }
}

// MARK: - SVG

/// An SVG's bytes and its own size, read off the main actor to decide how it shows.
struct SVGFile: @unchecked Sendable {
    let data: Data
    let size: CGSize
    /// Each read its own: a file changed on disk is shown afresh.
    let id = UUID()

    /// An SVG with no size of its own, as a browser draws one: 300 × 150.
    static let unmeasured = CGSize(width: 300, height: 150)

    /// The file and its size; one that can't be measured at `unmeasured`, still drawn as an
    /// image (no script). Nil only when it can't be read.
    static func read(_ url: URL) -> SVGFile? {
        guard let data = FileBytes.read(url, cap: Limit.renderBytes) else { return nil }
        return SVGFile(data: data, size: ownSize(data) ?? unmeasured)
    }

    /// From the root tag, so a large file isn't parsed for it; else as the system draws it. The
    /// system's SVG objects are let go as soon as it's measured (a pool around it).
    static func ownSize(_ data: Data) -> CGSize? {
        if let size = rootSize(data) { return size }
        return autoreleasepool {
            guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
            return image.size
        }
    }

    /// `width`/`height` in px (or unitless), else the `viewBox`'s, from the `<svg>` tag.
    static func rootSize(_ data: Data) -> CGSize? {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        guard let open = head.range(of: "<svg", options: .caseInsensitive),
            let close = head[open.upperBound...].firstIndex(of: ">")
        else { return nil }
        let tag = String(head[open.upperBound..<close])
        func attribute(_ name: String) -> String? {
            guard let match = tag.range(of: "(^|\\s)\(name)\\s*=\\s*[\"']([^\"']*)[\"']", options: .regularExpression) else { return nil }
            let text = tag[match]
            guard let quote = text.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
            return String(text[text.index(after: quote)..<text.index(before: text.endIndex)])
        }
        func length(_ value: String?) -> CGFloat? {
            guard var value = value?.trimmingCharacters(in: .whitespaces), !value.hasSuffix("%") else { return nil }
            if value.hasSuffix("px") { value.removeLast(2) }
            return Double(value).map { CGFloat($0) }.flatMap { $0 > 0 ? $0 : nil }
        }
        if let width = length(attribute("width")), let height = length(attribute("height")) {
            return CGSize(width: width, height: height)
        }
        let box = attribute("viewBox")?.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        if let box, box.count == 4, box[2] > 0, box[3] > 0 { return CGSize(width: box[2], height: box[3]) }
        return nil
    }
}

/// An SVG in the image viewer, drawn by WebKit as vectors (`VectorPage`: an image, so no script
/// in it runs), measured or not; never as an HTML page.
private struct SVGView: View {
    let file: FileInfo
    let context: RendererContext
    @StateObject private var loaded = Local<Loaded<SVGFile>>(.loading)

    var body: some View {
        Group {
            switch loaded.value {
            case .loading: RendererLoading()
            case .tooLarge: RendererState.tooLarge(file, context: context)
            case .failed(let why): RendererState.cantRender(file, reason: why, context: context, hasRaw: SVGRenderer.hasRaw)
            case .ready(let svg): ImageFileView(file: file, context: context, svg: svg).id(svg.id)
            }
        }
        .background(Theme.background)
        .task(id: context.reloadToken) { await load() }
    }

    private func load() async {
        guard file.size <= Limit.renderBytes else {
            loaded.value = .tooLarge
            return
        }
        let url = file.url
        if let svg = await FileBytes.off({ SVGFile.read(url) }) {
            loaded.value = .ready(svg)
        } else {
            loaded.value = .failed("It couldn't be read.")
        }
    }
}
