import AppKit
import Observation
import SwiftUI

/// Menu data shared by pointer menus, compact pickers and native text controls.
@MainActor
struct OptionItem {
    let title: String
    var enabled = true
    var checked = false
    var destructive = false
    /// Optional semantic text colour for file-status rows; ordinary menu actions stay neutral.
    var tint: Color?
    var children: [OptionItem] = []
    var action: (() -> Void)?
    /// A symbol before the title, and the key that does the same, after it (learnt by being seen).
    var glyph: String?
    /// KoreNet's own glyph before the title instead (the device list's box, phone…).
    var netGlyph: NetGlyph.Kind?
    var key: String?
    /// A line that says something (a folder's Info), its value where a key goes: in the text's
    /// colour, never chosen or hovered.
    var fact = false
    var separator: Bool { title.isEmpty && action == nil && children.isEmpty }

    /// A fact line: `title`, then its `value`.
    static func fact(_ title: String, _ value: String = "", glyph: String? = nil, tint: Color? = nil) -> Self {
        var item = Self(title, enabled: false, tint: tint, glyph: glyph, key: value.isEmpty ? nil : value)
        item.fact = true
        return item
    }

    init(_ title: String, enabled: Bool = true, checked: Bool = false, destructive: Bool = false, tint: Color? = nil,
         glyph: String? = nil, netGlyph: NetGlyph.Kind? = nil, key: String? = nil, children: [OptionItem] = [], action: (() -> Void)? = nil) {
        self.glyph = glyph
        self.netGlyph = netGlyph
        self.key = key
        self.title = title
        self.enabled = enabled
        self.checked = checked
        self.destructive = destructive
        self.tint = tint
        self.children = children
        self.action = action
    }
    static var rule: Self { Self("") }
}

@MainActor
extension Array where Element == OptionItem {
    /// Rules only between entries: none first or last, and a run of them one (a native menu's
    /// hidden items leave the rules around them side by side).
    var ruled: [OptionItem] {
        var kept: [OptionItem] = []
        for item in self where !(item.separator && kept.last?.separator ?? true) { kept.append(item) }
        if kept.last?.separator == true { kept.removeLast() }
        return kept
    }
}

/// One in-window menu at a time. Opening it keeps the editor/transcript's first responder,
/// so Copy, Paste and selection continue to target the original view.
@MainActor @Observable
final class OptionsMenu {
    static let shared = OptionsMenu()
    /// Storylines: what the popups did last (shown, closed, a secondary click's routing), for a
    /// failed pick to say.
    static var storyTrail: [String] = []
    static func storyNote(_ line: String) {
        guard StoryHost.installed else { return }
        storyTrail = Array((storyTrail + [line]).suffix(8))
    }
    private(set) var items: [OptionItem] = []
    /// Storylines: the items of the menu open now, by title (`StoryMenus`).
    static var storyOpen: [String] { shared.items.map(\.title) }
    private(set) var selected: Int?
    private(set) var parents: [[OptionItem]] = []
    @ObservationIgnored private weak var owner: NSWindow?
    @ObservationIgnored private var host: NSHostingView<OptionsList>?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var nativeMenu: NSMenu?
    @ObservationIgnored private var anchor = CGPoint.zero
    /// Where the last menu opened, and in which window: a choice that opens a popup of its own
    /// (a folder's Info) opens it there.
    var lastPlace: (point: CGPoint, window: NSWindow)? { lastWindow.map { (anchor, $0) } }
    @ObservationIgnored private weak var lastWindow: NSWindow?
    /// Told once when this menu closes, however it does (a count it shows stops).
    @ObservationIgnored private var closed: (() -> Void)?
    @ObservationIgnored private var width: CGFloat?
    @ObservationIgnored private var source = ""
    /// Who opened the menu up now (its `source`), observed: a control lit while its own menu shows.
    private(set) var openSource: String?
    @ObservationIgnored private static var nativeMonitor: Any?

    static func install() {
        guard nativeMonitor == nil else { return }
        nativeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            // Under a question (`KoreAsk`) the page takes no clicks, a menu's included.
            guard !KoreAsk.shared.isOpen else { return event }
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  let window = event.window, let content = window.contentView,
                  shared.retargetContextClick(event) else { return event }
            if let responder = window.firstResponder as? SelectionResponderView,
               responder.selection?.hasSelection == true, let scroll = responder.enclosingScrollView,
               scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) { return event }
            var view = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
            while let current = view {
                if current is EditorTextView { break }
                if let text = current as? NSTextView {
                    guard Self.prepareTextContext(text, event: event) else { return event }
                    if let menu = text.menu(for: event), shared.showNative(menu, event: event, view: text) { return nil }
                    break
                }
                view = current.superview
            }
            let targets = ContextOptions.Target.all.allObjects.filter {
                let point = $0.convert(event.locationInWindow, from: nil)
                return $0.window === window && !$0.isHiddenOrHasHiddenAncestor
                    && $0.bounds.contains(point) && $0.visibleRect.contains(point) && $0.offers(event)
            }
            Self.storyNote("secondary at \(event.locationInWindow): \(targets.map(\.source)); near \(ContextOptions.Target.all.allObjects.filter { $0.window === window && $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }.map { "\($0.source) visible \($0.visibleRect) hidden \($0.isHiddenOrHasHiddenAncestor)" })")
            // A modal's own menu, over whatever it covers.
            let shown = targets.contains(where: \.modal) ? targets.filter(\.modal) : targets
            if let target = shown.min(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) {
                target.show(event)
                return nil
            }
            return event
        }
    }

    /// An outside secondary click both dismisses this menu and opens the new target's.
    /// Inside clicks stay with the hosting view rather than the surface beneath it.
    func retargetContextClick(_ event: NSEvent) -> Bool {
        if let host, event.window === owner,
           host.bounds.contains(host.convert(event.locationInWindow, from: nil)) { return false }
        close()
        return true
    }

    /// The local monitor consumes the native press, so perform its focus and word selection
    /// before AppKit constructs/validates a text menu. An existing selection stays intact.
    static func prepareTextContext(_ text: NSTextView, event: NSEvent) -> Bool {
        guard text.isSelectable, text.window?.makeFirstResponder(text) == true else { return false }
        let length = (text.string as NSString).length
        let index = min(length, text.characterIndexForInsertion(at: text.convert(event.locationInWindow, from: nil)))
        if !text.selectedRanges.contains(where: { NSLocationInRange(index, $0.rangeValue) }) {
            let range = NSRange(location: index, length: 0)
            text.setSelectedRange(length == 0 ? range : text.selectionRange(forProposedRange: range, granularity: .selectByWord))
        }
        return true
    }

    @discardableResult
    func showNative(_ menu: NSMenu, event: NSEvent, view: NSView) -> Bool {
        guard let window = view.window else { return false }
        let entries = Self.nativeItems(menu, source: view)
        guard !entries.isEmpty else { return false }
        show(entries, at: event.locationInWindow, in: window, source: "text")
        nativeMenu = menu
        return true
    }

    private static func nativeItems(_ menu: NSMenu, source: NSView) -> [OptionItem] {
        menu.delegate?.menuNeedsUpdate?(menu)
        // Right-clicks can arrive before the source window becomes key. Validate text
        // commands against their source rather than another window's responder chain.
        for item in menu.items where item.target == nil {
            if let selector = item.action, source.responds(to: selector) { item.target = source }
        }
        let submenus = Dictionary(uniqueKeysWithValues: menu.items.compactMap { item -> (ObjectIdentifier, [OptionItem])? in
            guard let submenu = item.submenu else { return nil }
            return (ObjectIdentifier(item), nativeItems(submenu, source: source))
        })
        menu.update()
        return menu.items.filter { !$0.isHidden }.map { item in
            if item.isSeparatorItem { return .rule }
            let action: (() -> Void)? = item.action.flatMap { selector in
                guard let target = NSApp.target(forAction: selector, to: item.target, from: item) else { return nil }
                return { withExtendedLifetime(menu) { _ = NSApp.sendAction(selector, to: target, from: item) } }
            }
            return OptionItem(item.title, enabled: item.isEnabled, checked: item.state == .on,
                              children: submenus[ObjectIdentifier(item)] ?? [], action: action)
        }
    }

    /// `width`: a short menu's own (the Devices +'s two rows); else every option popup's.
    func show(_ entries: [OptionItem], at point: CGPoint, in window: NSWindow, source: String, width: CGFloat? = nil, closed: (() -> Void)? = nil) {
        close()
        Self.storyNote("show \(source): \(entries.count) entries")
        let entries = entries.ruled
        guard !entries.isEmpty, window.contentView != nil else { return }
        owner = window
        lastWindow = window
        self.closed = closed
        items = entries
        parents = []
        selected = nil
        anchor = point
        self.width = width
        self.source = source
        openSource = source
        let host = NSHostingView(rootView: OptionsList(menu: self))
        host.setAccessibilityRole(.menu)
        self.host = host
        window.contentView?.addSubview(host)
        place()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didResizeNotification,
                     NSWindow.willMiniaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
        UILog.event("options-open", ["source": source])
    }

    private func place() {
        guard let content = owner?.contentView, let host else { return }
        // As tall as its items, so a long menu (a folder's) shows whole; only a window too short
        // for it leaves the rest to scroll (`fitting`).
        let height = CGFloat(items.filter { !$0.separator }.count + (parents.isEmpty ? 0 : 1)) * Layout.Options.menuRow
            + CGFloat(items.filter(\.separator).count) * (Stroke.hairline + Space.xxs * 2) + Space.xs * 2
        let point = content.convert(anchor, from: nil)
        host.frame = Self.fitting(point: point, size: CGSize(width: width ?? Layout.Options.width, height: height),
                                  bounds: content.bounds, flipped: content.isFlipped)
    }

    static func fitting(point: CGPoint, size: CGSize, bounds: CGRect, flipped: Bool) -> CGRect {
        let room = bounds.insetBy(dx: Space.sm, dy: Space.sm)
        let width = min(size.width, max(0, room.width)), height = min(size.height, max(0, room.height))
        return CGRect(x: min(max(point.x, room.minX), room.maxX - width),
                      y: min(max(flipped ? point.y : point.y - height, room.minY), room.maxY - height), width: width, height: height)
    }

    /// The open popup's lines, new (a folder's Info as it counts); nothing when `source`'s isn't
    /// the one open.
    func update(_ entries: [OptionItem], source: String) {
        guard host != nil, openSource == source else { return }
        items = entries.ruled
        selected = nil
        place()
    }

    /// A menu is up.
    var isOpen: Bool { host != nil }

    /// The event is a press inside the menu (a popup under it keeps itself open for it).
    func holds(_ event: NSEvent) -> Bool {
        guard let host, event.window === owner else { return false }
        return host.bounds.contains(host.convert(event.locationInWindow, from: nil))
    }

    func hover(_ index: Int) { if items[index].enabled && !items[index].separator { selected = index } }

    func choose(_ index: Int) {
        guard items.indices.contains(index), items[index].enabled, !items[index].separator else { return }
        let item = items[index]
        StoryHost.touch("menu \(source)|\(item.title)")
        if !item.children.isEmpty {
            parents.append(items)
            items = item.children.ruled
            selected = nil
            place()
        } else if let action = item.action {
            UILog.event("options-pick", ["source": source, "item": String(index), "title": String(item.title.prefix(40))])
            close()
            action()
        }
    }

    func back() {
        guard let previous = parents.popLast() else { return }
        items = previous
        selected = nil
        place()
    }

    /// The click lands on this popup (its rows), not on what it covers.
    func covers(_ event: NSEvent) -> Bool {
        guard let host, event.window === owner else { return false }
        return host.bounds.contains(host.convert(event.locationInWindow, from: nil))
    }

    func close() {
        if host != nil { Self.storyNote("close \(openSource ?? "?")") }
        let done = closed
        closed = nil
        host?.removeFromSuperview()
        host = nil
        if openSource != nil { openSource = nil }
        nativeMenu = nil
        owner = nil
        items = []
        parents = []
        selected = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        done?()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let owner, let host else { return event }
        guard event.window === owner else { close(); return event }
        if event.type == .keyDown {
            switch event.keyCode {
            case 53: close()
            case 123: if parents.isEmpty { close() } else { back() }
            case 124: if let selected, !items[selected].children.isEmpty { choose(selected) }
            case 36, 76, 49: if let selected { choose(selected) }
            case 125, 126, 48:
                let backwards = event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
                let available = items.indices.filter { items[$0].enabled && !items[$0].separator }
                if !available.isEmpty {
                    let current = selected.flatMap { available.firstIndex(of: $0) }
                    let next = current.map { ($0 + (backwards ? available.count - 1 : 1)) % available.count }
                        ?? (backwards ? available.count - 1 : 0)
                    selected = available[next]
                }
            default:
                if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   let text = event.charactersIgnoringModifiers, !text.isEmpty,
                   let match = items.indices.first(where: { items[$0].enabled && !items[$0].separator && items[$0].title.localizedLowercase.hasPrefix(text.localizedLowercase) }) {
                    selected = match
                } else { close(); return event }
            }
            return nil
        }
        if event.type == .scrollWheel {
            if !host.bounds.contains(host.convert(event.locationInWindow, from: nil)) { close() }
        } else if !host.bounds.contains(host.convert(event.locationInWindow, from: nil)) { close() }
        return event
    }
}

private struct OptionsList: View {
    let menu: OptionsMenu
    /// The check column, kept only while an entry has a mark (a check, or Back's chevron):
    /// otherwise labels start at a row's own inset, as Kore's other lists do.
    private var gutter: Bool { !menu.parents.isEmpty || menu.items.contains(where: \.checked) }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !menu.parents.isEmpty {
                        Button(action: menu.back) { label("Back", symbol: "chevron.left", tint: Theme.secondary) }
                            .buttonStyle(.plain)
                            .storyID(StoryID.Options.back)
                    }
                    ForEach(Array(menu.items.enumerated()), id: \.offset) { index, item in
                        if item.separator {
                            Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.xxs)
                        } else if item.fact {
                            label(item.title, symbol: nil, tint: item.tint ?? Theme.text, glyph: item.glyph, glyphWidth: Layout.Options.factGlyph, key: item.key)
                                .tip(item.title)
                                .storyID(StoryID.Options.item(index))
                        } else {
                            Button { menu.choose(index) } label: {
                                label(item.title, symbol: item.checked ? "checkmark" : nil,
                                      tint: !item.enabled ? Theme.tertiary : item.destructive ? Theme.danger : item.tint ?? Theme.text,
                                      branch: !item.children.isEmpty, glyph: item.glyph, netGlyph: item.netGlyph, key: item.key)
                            }
                            .buttonStyle(.plain)
                            .disabled(!item.enabled)
                            .tip(item.title)
                            .accessibilityAddTraits(item.checked ? .isSelected : [])
                            .background(menu.selected == index ? Theme.Row.selected(.surface) : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                            .onHover { if $0 { menu.hover(index) } }
                            .id(index)
                            .storyID(StoryID.Options.item(index))
                        }
                    }
                }
                .padding(Space.xs)
            }
            .onChange(of: menu.selected) { _, index in if let index { proxy.scrollTo(index) } }
        }
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .preferredColorScheme(.dark)
        .storyMark(StoryID.Options.panel)
    }

    private func label(_ text: String, symbol: String?, tint: SwiftUI.Color, branch: Bool = false, glyph: String? = nil, glyphWidth: CGFloat? = nil,
                       netGlyph: NetGlyph.Kind? = nil, key: String? = nil) -> some View {
        HStack(spacing: Space.sm) {
            if gutter { Image(systemName: symbol ?? "checkmark").opacity(symbol == nil ? 0 : 1).font(Chrome.glyphCrumb) }
            if let glyph { Image(systemName: glyph).font(Chrome.caption).foregroundStyle(Theme.secondary).frame(width: glyphWidth) }
            if let netGlyph { NetGlyph(kind: netGlyph).foregroundStyle(Theme.secondary) }
            Text(text).font(Chrome.caption).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if let key { Text(key).font(Chrome.caption).foregroundStyle(Theme.tertiary).padding(.leading, Space.lg) }
            if branch { Image(systemName: "chevron.right").font(Chrome.glyphCrumb).foregroundStyle(Theme.secondary) }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, Space.sm)
        .frame(maxWidth: .infinity, minHeight: Layout.Options.menuRow, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Where a secondary click landed in a target over many rows: in the target (top-left origin)
/// and in SwiftUI's global space.
struct ContextPoint {
    let local: CGPoint
    let global: CGPoint
}

private struct ContextOptions: NSViewRepresentable {
    let items: () -> [OptionItem]
    let source: String
    var modal = false
    /// A secondary click that opens a popup of its own rather than a list of items.
    var perform: (() -> Void)? = nil
    /// Many rows' one target: the items for the row at a point, nil where there's none.
    var rows: ((ContextPoint) -> (() -> [OptionItem])?)? = nil
    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) {
        view.items = items; view.source = source; view.modal = modal; view.perform = perform; view.rows = rows
    }
    final class Target: NSView {
        static let all = NSHashTable<Target>.weakObjects()
        var items: (() -> [OptionItem])?
        var source = ""
        /// Over the rest of the window (the image viewer): it wins over the targets it covers.
        var modal = false
        var perform: (() -> Void)?
        var rows: ((ContextPoint) -> (() -> [OptionItem])?)?
        override var isFlipped: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { Self.all.remove(self) } else { Self.all.add(self) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        private func rowItems(_ event: NSEvent) -> (() -> [OptionItem])? {
            guard let rows, let content = window?.contentView else { return nil }
            let at = event.locationInWindow
            return rows(ContextPoint(local: convert(at, from: nil), global: CGPoint(x: at.x, y: content.bounds.height - at.y)))
        }
        /// A many-rows target takes the click only on a row.
        func offers(_ event: NSEvent) -> Bool { rows == nil || rowItems(event) != nil }
        func show(_ event: NSEvent) {
            if let perform { return perform() }
            guard let window else { return }
            let items = rows == nil ? items : rowItems(event)
            OptionsMenu.shared.show(items?() ?? [], at: event.locationInWindow, in: window, source: source)
        }
    }
}

extension View {
    func koreContextMenu(_ source: String, modal: Bool = false, items: @escaping () -> [OptionItem]) -> some View {
        overlay { ContextOptions(items: items, source: source, modal: modal).accessibilityHidden(true) }
    }

    /// One target over many rows, in place of one per row: `rows` gives the items of the row
    /// at a click's point, nil off the rows. The routing is `koreContextMenu`'s.
    func koreRowsMenu(_ source: String, rows: @escaping (ContextPoint) -> (() -> [OptionItem])?) -> some View {
        overlay { ContextOptions(items: { [] }, source: source, rows: rows).accessibilityHidden(true) }
    }

    /// A hover tooltip that steps aside while a Kore popup is open: AppKit's tooltip areas
    /// don't know the popup covers them, so a row under it would show its tip over the popup.
    func popupAwareHelp(_ text: String) -> some View {
        modifier(PopupAwareHelp(text: text))
    }

    /// A secondary click (right or ⌃-click) that opens the view's own popup: the same routing as
    /// `koreContextMenu`, so it wins over the views under it.
    func koreSecondaryClick(_ source: String, perform: @escaping () -> Void) -> some View {
        overlay { ContextOptions(items: { [] }, source: source, perform: perform).accessibilityHidden(true) }
    }
}

/// Kore's tip (`KoreTip`), which stays away while a Kore popup is up; a KoreNet popup's own
/// views keep theirs.
private struct PopupAwareHelp: ViewModifier {
    let text: String
    @Environment(\.insideNetPopup) private var inside
    func body(content: Content) -> some View {
        content.tip(inside || NetPopupHost.shared.showing == nil ? text : "")
    }
}

private struct InsideNetPopupKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The view is drawn in a KoreNet popup (`NetPopupHost`).
    var insideNetPopup: Bool {
        get { self[InsideNetPopupKey.self] }
        set { self[InsideNetPopupKey.self] = newValue }
    }
}

struct OptionMenuButton<Label: View>: View {
    let source: String
    let items: () -> [OptionItem]
    var chevron = true
    @ViewBuilder let label: () -> Label
    @StateObject private var anchor = Held(WeakAnchor())
    var body: some View {
        Button {
            guard let view = anchor.value.view, let window = view.window else { return }
            let point = view.convert(CGPoint(x: view.bounds.minX, y: view.isFlipped ? view.bounds.maxY : view.bounds.minY), to: nil)
            OptionsMenu.shared.show(items(), at: point, in: window, source: source)
        } label: {
            HStack(spacing: Space.xs) { label(); if chevron { Image(systemName: "chevron.down").font(Chrome.glyphCrumb).foregroundStyle(Theme.secondary) } }
        }
        .buttonStyle(.plain)
        .background(AnchorView(anchor: anchor.value))
    }
    private final class WeakAnchor { weak var view: NSView? }
    private struct AnchorView: NSViewRepresentable {
        let anchor: WeakAnchor
        func makeNSView(context: Context) -> NSView { let view = NSView(); anchor.view = view; return view }
        func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
    }
}

extension Layout {
    enum Options {
        @MainActor static var width: CGFloat { Zoom.pt(280) }
        @MainActor static var row: CGFloat { Zoom.pt(28) }
        /// A right-click menu's row: compact, so a folder's whole menu fits without scrolling.
        @MainActor static var menuRow: CGFloat { Zoom.pt(22) }
        /// A folder's Info: room for "1,204 files · 88 folders" beside its label.
        @MainActor static var infoWidth: CGFloat { Zoom.pt(320) }
        /// A fact line's glyph: one width, so the names after a folder and a file line up.
        @MainActor static var factGlyph: CGFloat { Zoom.pt(16) }
    }
}
extension StoryID {
    package enum Options {
        package static let panel = StoryID(.editor, "options")
        package static let back = panel.part(.previous)
        package static func item(_ index: Int) -> StoryID { StoryID(.editor, "options.item", key: String(index)) }
        /// The open popup's rows, by their words, and whether each can be chosen.
        @MainActor package static var rows: [(title: String, enabled: Bool)] { OptionsMenu.shared.items.map { ($0.title, $0.enabled) } }
    }
}

/// Storylines: the options menu open now, by its items' titles.
@MainActor
package enum StoryMenus {
    /// What the popups did last: shown, closed, a secondary click's routing.
    package static var trail: [String] { OptionsMenu.storyTrail }
    package static var open: [String] { OptionsMenu.storyOpen }
}
