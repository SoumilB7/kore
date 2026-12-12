import AppKit
import KoreCore
import SwiftUI
import WebKit

enum HTMLRenderer: FileRenderer {
    static let id = "html"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { ["html", "htm", "xhtml"].contains(file.ext) }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(HTMLView(file: file, context: context))
    }

    static func readable(page url: URL, folder: URL) -> URL {
        SafeOpen.inside(url, folder) ? folder : url
    }
}

enum SVGRenderer: FileRenderer {
    static let id = "svg"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { file.ext == "svg" }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(SVGView(file: file, context: context))
    }
}

private struct HTMLView: View {
    let file: FileInfo
    let context: RendererContext
    @StateObject private var blocked = Local(false)
    @StateObject private var hasScripts = Local(false)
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
        .task(id: context.reloadToken) {
            let url = file.url
            hasScripts.value = await FileBytes.off { FileBytes.read(url, cap: Limit.renderBytes).map(PageScripts.has) ?? false }
        }
        .rendererKeys { key, flags, _ in PageZoom.keys(key, flags, page.view) }
    }
}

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

@MainActor enum PageScripts {
    private static var allowed: Set<String> = []

    static func on(_ file: URL) -> Bool { allowed.contains(realPath(file.path)) }

    nonisolated static func has(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        return text.range(of: #"<script\b|\son[a-z]+\s*=|javascript:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func allow(_ file: URL) {
        allowed.insert(realPath(file.path))
        UILog.event("html-scripts-on")
    }
}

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

    func takeGesture() -> Bool {
        defer { gesture = nil }
        guard let gesture else { return false }
        return ContinuousClock.now - gesture < .seconds(1)
    }

    fileprivate func storyClicked() { gesture = .now }
}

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

@MainActor package enum KeptPages {
    package static let limit = 4
    private static var recent: [Weak] = []

    private struct Weak {
        weak var page: WebPageState?
    }

    static func use(_ page: WebPageState) {
        if recent.last?.page === page { return }
        recent.removeAll { $0.page == nil || $0.page === page }
        recent.append(Weak(page: page))
        while recent.count > limit,
            let index = recent.firstIndex(where: { $0.page !== page && $0.page?.onScreen == false })
        {
            recent.remove(at: index).page?.release()
        }
    }
}

@MainActor final class WebPageState {
    fileprivate private(set) var view: WKWebView?
    fileprivate let delegate = WebPage.Delegate()
    private var loaded: (url: URL, token: Int, scripts: Bool)?
    fileprivate var restore: Place?
    var blocked = false

    fileprivate struct Place {
        var url: URL?
        var scroll: CGPoint
        var magnification: CGFloat
    }

    init() { delegate.state = self }

    var onScreen: Bool { view?.window != nil }

    fileprivate func show(_ page: WebPage) -> WKWebView {
        delegate.update(page)
        let view = self.view ?? make(page)
        KeptPages.use(self)
        if loaded?.url != page.url || loaded?.token != page.reloadToken || loaded?.scripts != page.scripts {
            let changed = loaded?.url == page.url
            loaded = (page.url, page.reloadToken, page.scripts)
            if changed {
                let magnification = view.magnification
                view.evaluateJavaScript(Self.whereScript) { [weak self, weak view] result, _ in
                    guard let self, let view, self.view === view else { return }
                    self.restore = Place(url: nil, scroll: Self.point(result), magnification: magnification)
                    Self.load(view, page.url, readable: page.readable)
                }
            } else {
                let url = restore?.url.flatMap { $0.path == page.url.path ? $0 : nil } ?? page.url
                Self.load(view, url, readable: page.readable)
            }
        }
        return view
    }

    private func make(_ page: WebPage) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(page.rules)
        configuration.userContentController.add(delegate, contentWorld: .defaultClient, name: "kore")
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPage.remoteProbe, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPage.noPeers, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        configuration.defaultWebpagePreferences.allowsContentJavaScript = page.scripts
        let view = GestureWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = delegate
        view.allowsMagnification = true
        view.autoresizingMask = [.width, .height]
        self.view = view
        return view
    }

    fileprivate func finished(_ view: WKWebView) {
        guard let place = restore, view === self.view else { return }
        restore = nil
        if place.magnification != 1 { view.magnification = place.magnification }
        view.evaluateJavaScript("window.scrollTo(\(place.scroll.x), \(place.scroll.y))")
    }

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

    private static func load(_ view: WKWebView, _ url: URL, readable: URL) {
        view.loadFileURL(url, allowingReadAccessTo: readable)
        let file = URL(fileURLWithPath: url.path)
        Task { @MainActor [weak view] in
            let data = await FileBytes.off { namesEncoding(file) ? nil : FileBytes.read(file, cap: Limit.renderBytes) }
            guard let data, let view else { return }
            view.load(data, mimeType: "text/html", characterEncodingName: "utf-8", baseURL: url)
        }
    }

    nonisolated static func namesEncoding(_ url: URL) -> Bool {
        guard let head = FileBytes.head(url, 1024) else { return true }
        if head.starts(with: [0xEF, 0xBB, 0xBF]) || head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) { return true }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return text.contains("charset") || (text.hasPrefix("<?xml") && text.contains("encoding="))
    }

    var storyMagnification: Double? { view.map { Double($0.magnification) } }

    private static let whereScript = "[window.scrollX, window.scrollY]"

    private static func point(_ result: Any?) -> CGPoint {
        guard let numbers = result as? [NSNumber], numbers.count == 2 else { return .zero }
        return CGPoint(x: numbers[0].doubleValue, y: numbers[1].doubleValue)
    }

    func storyClick(_ selector: String, real: Bool) async {
        guard let view = view as? GestureWebView, view.window != nil else { return }
        if real { view.storyClicked() }
        let quoted = String(data: try! JSONEncoder().encode(selector), encoding: .utf8)!
        _ = try? await view.evaluateJavaScript("document.querySelector(\(quoted)).click(); 1")
    }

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
    let scripts: Bool
    let follow: (URL) -> Void
    let blocked: () -> Void

    var readable: URL { HTMLRenderer.readable(page: url, folder: folder) }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        place(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) { place(in: container) }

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

    static let noPeers = """
        (() => {
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCIceCandidate',
                              'RTCSessionDescription', 'RTCRtpSender', 'RTCRtpReceiver', 'RTCRtpTransceiver', 'RTCIceTransport',
                              'RTCDtlsTransport', 'RTCSctpTransport', 'RTCCertificate']) {
            try { Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false }); } catch (_) {}
          }
        })();
        """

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

struct SVGFile: @unchecked Sendable {
    let data: Data
    let size: CGSize
    let id = UUID()

    static let unmeasured = CGSize(width: 300, height: 150)

    static func read(_ url: URL) -> SVGFile? {
        guard let data = FileBytes.read(url, cap: Limit.renderBytes) else { return nil }
        return SVGFile(data: data, size: ownSize(data) ?? unmeasured)
    }

    static func ownSize(_ data: Data) -> CGSize? {
        if let size = rootSize(data) { return size }
        return autoreleasepool {
            guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
            return image.size
        }
    }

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
