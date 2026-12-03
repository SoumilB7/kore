import AppKit
import KoreCore
import SwiftUI
import WebKit

/// HTML files in a web view with no chrome (look §2): the page keeps its own colours, it may
/// read files in the folder and nothing from the network, and links to other files open them
/// in Kore. The web view stays with its tab while the tab hides (`KeptPages`), so the page comes
/// back as it was left.
enum HTMLRenderer: FileRenderer {
    static let id = "html"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { ["html", "htm", "xhtml"].contains(file.ext) }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(HTMLView(file: file, context: context))
    }
}

/// SVG files in the image viewer, as vectors that animate, fitted inside the margin up or down;
/// the file as an HTML page when it can't be measured as an SVG.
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
    @StateObject private var rules = Local<WKContentRuleList?>(OfflineRules.compiled)

    var body: some View {
        let page = context.memory.state { WebPageState() }
        VStack(spacing: 0) {
            if blocked.value || page.blocked {
                RendererNotice(message: "Remote content was blocked.", point: Theme.secondary)
            }
            if file.size > Limit.renderBytes {
                RendererState.tooLarge(file, context: context)
            } else if let rules = rules.value {
                WebPage(
                    page: page, url: file.url, folder: context.folder, rules: rules, reloadToken: context.reloadToken,
                    openFile: context.openURL, blocked: { blocked.value = true })
            } else {
                RendererLoading()
            }
        }
        .task {
            if rules.value == nil { rules.value = await OfflineRules.shared() }
            RenderTiming.ready(HTMLRenderer.id)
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
    private var loaded: (url: URL, token: Int)?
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
        if loaded?.url != page.url || loaded?.token != page.reloadToken {
            let changed = loaded?.url == page.url
            loaded = (page.url, page.reloadToken)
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
        configuration.userContentController.add(delegate, name: "kore")
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPage.remoteProbe, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: configuration)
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
    let openFile: (URL) -> Void
    let blocked: () -> Void

    /// What the page may read: the window's folder, or the page's own when it's outside it (a
    /// page a chat linked to).
    var readable: URL {
        let root = realPath(folder.path), page = realPath(url.path)
        return page.hasPrefix(root + "/") ? folder : url.deletingLastPathComponent()
    }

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
        private var folder: URL?
        private var openFile: (URL) -> Void = { _ in }
        private var blocked: () -> Void = {}

        @MainActor func update(_ view: WebPage) {
            page = view.url
            folder = view.readable
            openFile = view.openFile
            blocked = view.blocked
        }

        func detach() {
            openFile = { _ in }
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

        /// The page itself loads; a link to another file in the folder opens in Kore, a web link
        /// in the browser, and anything else stays put.
        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            MainActor.assumeIsolated {
                guard action.navigationType == .linkActivated, let target = action.request.url else {
                    return decisionHandler(.allow)
                }
                if target.isFileURL {
                    let same = target.path == page?.path
                    if same { return decisionHandler(.allow) }  // an anchor on this page
                    // Real paths: the page is loaded from its real path, the folder may not be one.
                    if let folder, realPath(target.path).hasPrefix(realPath(folder.path) + "/") {
                        openFile(target.standardizedFileURL)
                    }
                } else if ["http", "https", "mailto"].contains(target.scheme ?? "") {
                    StoryHost.open(target)
                }
                decisionHandler(.cancel)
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

    static func read(_ url: URL) -> SVGFile? {
        guard let data = FileBytes.read(url, cap: Limit.renderBytes), let size = ownSize(data) else { return nil }
        return SVGFile(data: data, size: size)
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

/// An SVG in the image viewer, drawn by WebKit as vectors (`VectorPage`); the page as HTML only
/// when it can't be measured as an SVG.
private struct SVGView: View {
    let file: FileInfo
    let context: RendererContext
    @StateObject private var loaded = Local<Loaded<SVGFile>>(.loading)

    var body: some View {
        Group {
            switch loaded.value {
            case .loading: RendererLoading()
            case .tooLarge: RendererState.tooLarge(file, context: context)
            case .failed: HTMLView(file: file, context: context)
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
            loaded.value = .failed("")
        }
    }
}
