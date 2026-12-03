import AVFoundation
import AppKit
import KoreCore
import src
import SwiftUI
import UniformTypeIdentifiers

/// An image opened from a chip: zoom, pan, and mark it up with a pen before sending it. An SVG
/// is shown by WebKit (`vector`) as vectors that animate: zoom and pan, no pen.
@MainActor @Observable
final class ImageEditor: Identifiable {
    struct Stroke {
        let color: PenColor
        /// In image points, so it looks the same however far the image is zoomed.
        let width: CGFloat
        var points: [CGPoint]

        /// Smoothed through the midpoints of the sampled points.
        var path: CGPath {
            let path = CGMutablePath()
            guard let first = points.first else { return path }
            path.move(to: first)
            for (previous, point) in zip(points, points.dropFirst()) {
                path.addQuadCurve(to: CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2), control: previous)
            }
            path.addLine(to: points[points.count - 1])
            return path
        }
    }

    enum PenColor: CaseIterable {
        case red, yellow, green, blue, white

        var nsColor: NSColor {
            switch self {
            case .red: NSColor(red: 1, green: 0.27, blue: 0.23, alpha: 1)  // lint:allow pen colours are user content
            case .yellow: NSColor(red: 1, green: 0.84, blue: 0.04, alpha: 1)  // lint:allow
            case .green: NSColor(red: 0.2, green: 0.84, blue: 0.29, alpha: 1)  // lint:allow
            case .blue: NSColor(red: 0.04, green: 0.52, blue: 1, alpha: 1)  // lint:allow
            case .white: .white
            }
        }
    }

    let id = UUID()
    /// What's drawn: `picture` decoded for the zoom it's shown at, sized in points as the whole.
    @ObservationIgnored private(set) var image: NSImage
    /// The file or bytes it's decoded from again as the zoom changes; nil for a chip's
    /// thumbnail alone.
    @ObservationIgnored let picture: Picture?
    /// The longest side `image` was decoded to, and the decode on its way.
    @ObservationIgnored private var decodedSide = 0
    @ObservationIgnored private var decoding: (side: Int, task: Task<Void, Never>)?
    /// The SVG's page, in place of `image` and the canvas.
    let vector: VectorPage?
    /// The composer attachment this is, or nil for an image already sent.
    let pendingID: Attachment.ID?
    /// The original file, when there is one (Claude transcripts only keep the image data).
    let url: URL?

    var strokes: [Stroke] = [] { didSet { canvas?.needsDisplay = true } }
    var penOn = false { didSet { canvas?.penChanged() } }
    var color = PenColor.red
    /// Current magnification, for the percentage shown.
    var zoom: CGFloat = 1

    @ObservationIgnored weak var scrollView: ImageScrollView?
    @ObservationIgnored weak var canvas: ImageCanvasView?
    /// The zoom and middle to show at first, instead of fitting (a tab shown again).
    @ObservationIgnored var restore: ImageScrollView.Place?

    init?(_ attachment: Attachment, pending: Bool) {
        let picture = attachment.picture
        // The chip's thumbnail stretched to the whole, else a blank of its size, until the
        // picture's decoded for the view, off the main actor (`shown(at:backing:)`).
        guard let shown = attachment.thumbnail.map({ Self.stretched($0, to: picture?.size) }) ?? picture.map({ NSImage(size: $0.size) }),
            shown.size.width > 0, shown.size.height > 0
        else { return nil }
        image = shown
        self.picture = picture
        vector = nil
        pendingID = pending ? attachment.id : nil
        url = attachment.url
    }

    /// An SVG: read and measured by its page, off the main actor.
    init(vector: VectorPage, pendingID: Attachment.ID?) {
        image = NSImage(size: NSSize(width: 1, height: 1))
        picture = nil
        self.vector = vector
        self.pendingID = pendingID
        url = vector.url
        vector.zoomChanged = { [weak self] zoom in
            if let self, abs(self.zoom - zoom) > 0.0001 { self.zoom = zoom }
        }
    }

    /// An image file opened in a tab, decoded first at `side` (`load`): markup is added to a
    /// chat, never written to the file.
    init(picture: Picture, image: NSImage, side: Int, file url: URL) {
        self.image = image
        self.picture = picture
        decodedSide = side
        vector = nil
        pendingID = nil
        self.url = url
    }

    /// An image file's size from its header, then decoded to what a screen shows of it fitted;
    /// nil when it isn't a picture macOS reads. 100% is one image pixel per point, as in VS Code;
    /// `@2x` and `@3x` files are drawn at their scale.
    nonisolated static func load(_ url: URL, screen: Int) -> (picture: Picture, image: NSImage, side: Int)? {
        guard let picture = Picture(url: url) else { return nil }
        let side = picture.side(showing: CGFloat(screen), backing: 1)
        return picture.image(side: side).map { (picture, $0, side) }
    }

    private static func stretched(_ thumbnail: NSImage, to size: NSSize?) -> NSImage {
        guard let size, let copy = thumbnail.copy() as? NSImage else { return thumbnail }
        copy.size = size
        return copy
    }

    /// Shown at `magnification` on a `backing`× screen: decoded again, off the main actor, when
    /// that needs more of the picture than is decoded (zooming in) or far less (zooming out, so
    /// its memory goes back). Live pinches draw what's decoded and ask once they end.
    func shown(at magnification: CGFloat, backing: CGFloat) {
        guard let picture else { return }
        let side = picture.side(showing: max(picture.size.width, picture.size.height) * magnification, backing: backing)
        guard side != decodedSide, side != decoding?.side else { return }
        guard side > decodedSide || side * 4 <= decodedSide else { return }
        decoding?.task.cancel()
        decoding = (side, Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) { Decoded(picture.image(side: side)) }.value
            guard let self, !Task.isCancelled, let image = made.image else { return }
            self.image = image
            self.decodedSide = side
            self.decoding = nil
            self.canvas?.needsDisplay = true
            UILog.event("image-decode", ["side": String(side)])
        })
    }

    private struct Decoded: @unchecked Sendable {
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
    }

    func undo() { if !strokes.isEmpty { strokes.removeLast() } }
    func clear() { strokes.removeAll() }

    func zoomIn() { if let vector { vector.zoom(by: 1.25) } else { scrollView?.zoom(by: 1.25) } }
    func zoomOut() { if let vector { vector.zoom(by: 0.8) } else { scrollView?.zoom(by: 0.8) } }
    func zoomToFit() { if let vector { vector.fit() } else { scrollView?.fit() } }
    func actualSize() { if let vector { vector.setZoom(1) } else { scrollView?.setZoom(1) } }

    /// Pen markup: on pictures, not on an SVG.
    var markable: Bool { vector == nil }

    /// The window it shows in.
    var window: NSWindow? { canvas?.window ?? vector?.window }

    /// The image with its markup as it is now, at full resolution, as a new PNG file: drawn off
    /// the main actor (the whole picture is decoded for it).
    func render() -> Task<URL?, Never> {
        let markup = markup
        return Task.detached(priority: .userInitiated) { markup?.png().flatMap(Attachments.saveImage) }
    }

    /// The same as PNG data.
    func renderPNG() -> Task<Data?, Never> {
        let markup = markup
        return Task.detached(priority: .userInitiated) { markup?.png() }
    }

    private var markup: Markup? { vector == nil ? Markup(picture: picture, image: image, strokes: strokes) : nil }

    /// What `render` draws, taken on the main actor and drawn off it.
    private struct Markup: @unchecked Sendable {
        let picture: Picture?
        let image: NSImage
        let strokes: [Stroke]

        func png() -> Data? {
            // The whole picture (within `ImageDecode.maxPixels`), not the zoom's decode.
            let whole = picture.flatMap { $0.image(side: $0.fullSide) } ?? image
            return ImageEditor.png(whole, strokes)
        }
    }

    nonisolated private static func png(_ whole: NSImage, _ strokes: [Stroke]) -> Data? {
        guard let cgImage = whole.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let height = CGFloat(cgImage.height)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(cgImage.width), height: height))
        // Strokes are in image points, top-left origin.
        let scale = CGFloat(cgImage.width) / whole.size.width
        context.translateBy(x: 0, y: height)
        context.scaleBy(x: scale, y: -scale)
        for stroke in strokes { Self.draw(stroke, in: context) }
        guard let output = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
    }

    nonisolated static func draw(_ stroke: Stroke, in context: CGContext) {
        context.addPath(stroke.path)
        context.setStrokeColor(stroke.color.nsColor.cgColor)
        context.setLineWidth(stroke.width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
    }
}

/// What the chat's viewer shows: a picture (an SVG among them, as vectors) or a video.
enum ViewerContent {
    case image(ImageEditor)
    case video(FileInfo, id: UUID)

    var id: UUID {
        switch self {
        case .image(let editor): editor.id
        case .video(_, let id): id
        }
    }

    /// A chip's file as the viewer shows it; nil when there's nothing to show.
    @MainActor static func make(_ attachment: Attachment, pending: Bool) -> ViewerContent? {
        if let url = attachment.url, AttachedMedia.kind(of: url).video {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let file = FileInfo(url: url, type: UTType(filenameExtension: url.pathExtension), size: Int64(size), head: Data())
            return .video(file, id: UUID())
        }
        if let url = attachment.url, attachment.kind == .image, VectorPage.handles(url) {
            return .image(ImageEditor(vector: VectorPage(url: url), pendingID: pending ? attachment.id : nil))
        }
        return ImageEditor(attachment, pending: pending).map(ViewerContent.image)
    }
}

/// The modal over the chat: the picture or the video, a close button, and for a picture a
/// toolbar along the bottom (a video has AVKit's own controls).
struct ImageViewer: View {
    let content: ViewerContent
    /// "Done" for a composer image (applies the markup), "Add to message" for a sent one.
    let actionTitle: String
    let finish: () -> Void
    let close: () -> Void
    @StateObject private var keyMonitor = Local<Any?>(nil)
    @StateObject private var video = Held(VideoHandle())

    var body: some View {
        ZStack {
            Theme.background
            surface
                .padding(.top, Layout.Viewer.canvasTop)
                .padding(.bottom, editor == nil ? Layout.Viewer.canvasSide : Layout.Viewer.canvasBottom)
                .padding(.horizontal, Layout.Viewer.canvasSide)
            VStack {
                HStack {
                    Spacer()
                    toolButton("xmark", help: "Close (Esc)", action: close).storyID(StoryID.Viewer.close)
                }
                .padding(Layout.Viewer.closeInset)
                Spacer()
                if let editor {
                    ImageToolbar(editor: editor, actionTitle: actionTitle, finish: finish)
                        .padding(.bottom, Layout.Viewer.toolbarBottom)
                }
            }
        }
        .transition(.opacity)
        .onAppear {
            keyMonitor.value = WindowEvents.monitor(.keyDown) { handleKey($0) }
        }
        .onDisappear {
            if let monitor = keyMonitor.value { NSEvent.removeMonitor(monitor) }
            keyMonitor.value = nil
            video.value.player?.pause()
        }
    }

    private var editor: ImageEditor? {
        if case .image(let editor) = content { return editor }
        return nil
    }

    @ViewBuilder private var surface: some View {
        switch content {
        case .image(let editor):
            if let vector = editor.vector {
                VectorCanvas(page: vector)
                    .koreContextMenu("viewer", modal: true) { MediaMenu.items(.init(url: vector.url), openInKore: nil) }
            } else {
                ImageCanvas(editor: editor)
                    .storyID(StoryID.Viewer.canvas)
            }
        case .video(let file, _):
            let handle = video.value
            MediaFileView(
                file: file,
                context: RendererContext(
                    reloadToken: 0, folder: file.url.deletingLastPathComponent(), openURL: { _ in }, zoom: 1, memory: RendererMemory()),
                playerMade: { handle.player = $0 }
            )
            .background(WindowReader { handle.window = $0 })
            .koreContextMenu("viewer", modal: true) { MediaMenu.items(.init(url: file.url), openInKore: nil) }
        }
    }

    /// While open, the viewer has this window's keys (whatever holds focus underneath): Esc
    /// closes, Return finishes, ⌘Z undoes a stroke, ⌘= ⌘- ⌘0 zoom the image instead of the
    /// text; for a video, Space plays and pauses. Other plain keys are swallowed so nothing
    /// types into the hidden composer; other ⌘ shortcuts (⌘W, ⌘T…) still work.
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let window = editor?.window ?? video.value.window, event.window === window else { return event }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            guard let editor, flags.subtracting(.shift) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case "z": editor.undo()
            case "=", "+": editor.zoomIn()
            case "-": editor.zoomOut()
            case "0": editor.zoomToFit()
            default: return event
            }
            return nil
        }
        switch event.keyCode {
        case 53: close()
        case 36, 76: if editor != nil { finish() }
        case 49:
            if let player = video.value.player { player.rate == 0 ? player.play() : player.pause() }
        default: break
        }
        return nil
    }

    private func toolButton(_ symbol: String, help: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        IconButton(symbol: symbol, isOn: isOn, help: help, action: action)
    }
}

/// The viewer's video: its player once made, and its window, for the keys.
private final class VideoHandle {
    weak var player: AVPlayer?
    weak var window: NSWindow?
}

/// The viewer's bottom toolbar: zoom, the pen and its colours, undo, and the action (no pen on
/// an SVG). Shared by
/// the modal and the image file tab.
struct ImageToolbar: View {
    let editor: ImageEditor
    let actionTitle: String
    var actionHelp: String?
    var actionEnabled = true
    /// A plain button before the action ("Copy" in a file tab).
    var secondary: (title: String, help: String, run: () -> Void)?
    let finish: () -> Void

    var body: some View { toolbar }

    /// Full in a roomy window; in a narrow tile it drops the percentage, folds the pen colours
    /// into one swatch menu, and at the smallest keeps only zoom-to-fit, pen, undo and the action.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarRow(.full)
            toolbarRow(.compact)
            toolbarRow(.minimal)
        }
        .padding(.horizontal, Space.xl)
    }

    private enum Density { case full, compact, minimal }

    private func toolbarRow(_ density: Density) -> some View {
        FloatingBar {
            if density != .minimal {
                toolButton("minus.magnifyingglass", help: "Zoom out (⌘-)", action: editor.zoomOut)
            }
            if density == .full {
                Button(action: editor.actualSize) {
                    Text("\(Int((editor.zoom * 100).rounded()))%")
                        .font(Chrome.labelDigits)
                        .foregroundStyle(Theme.secondary)
                        .frame(width: Size.zoomLabel.width, height: Size.zoomLabel.height)
                        .contentShape(Rectangle())
                        .storyMark(StoryID.Viewer.zoom(Int((editor.zoom * 100).rounded())))
                }
                .buttonStyle(.plain)
                .tip("Actual size")
                .storyID(StoryID.Viewer.actualSize)
            }
            if density != .minimal {
                toolButton("plus.magnifyingglass", help: "Zoom in (⌘=)", action: editor.zoomIn)
            }
            toolButton("arrow.up.left.and.arrow.down.right", help: "Fit (⌘0)", action: editor.zoomToFit)
            divider
            if editor.markable { pen(density) }
            if let secondary {
                Button(secondary.title, action: secondary.run)
                    .buttonStyle(SubtleButtonStyle())
                    .lineLimit(1)
                    .fixedSize()
                    .tip(secondary.help)
                    .storyID(StoryID.Viewer.secondary)
                    .padding(.leading, Space.xs)
            }
            Button(actionTitle, action: finish).storyID(StoryID.Viewer.add)
                .buttonStyle(SubtleButtonStyle(prominent: true))
                .lineLimit(1)
                .fixedSize()
                .disabled(!actionEnabled)
                .tip(actionHelp ?? "\(actionTitle) (Return)")
                .padding(.leading, Space.xs)
        }
    }

    /// The pen, its colours, undo and clear, then a divider before the action.
    @ViewBuilder private func pen(_ density: Density) -> some View {
        toolButton("pencil", help: "Pen", isOn: editor.penOn) { editor.penOn.toggle() }
            .storyID(StoryID.Viewer.pen)
        if editor.penOn {
            if density == .full {
                ForEach(ImageEditor.PenColor.allCases, id: \.self) { color in
                    let story = StoryID.Viewer.swatch(String(describing: color))
                    Button {
                        editor.color = color
                    } label: {
                        swatch(color, selected: editor.color == color)
                    }
                    .buttonStyle(.plain)
                    .storyID(story)
                    .background(StoryAnchor(id: editor.color == color ? story.part(.selected).raw : nil, press: nil))
                }
            } else {
                OptionMenuButton(source: "pen-colour", items: {
                    ImageEditor.PenColor.allCases.map { color in
                        OptionItem(String(describing: color).capitalized, checked: editor.color == color) { editor.color = color }
                    }
                }) {
                    swatch(editor.color, selected: true)
                        .background(StoryAnchor(id: StoryID.Viewer.swatch(String(describing: editor.color)).part(.selected).raw, press: nil))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .tip("Pen colour")
                .storyID(StoryID.Viewer.penColour)
            }
        }
        toolButton("arrow.uturn.backward", help: "Undo (⌘Z)", action: editor.undo)
            .disabled(editor.strokes.isEmpty)
            .storyMark(StoryID.Viewer.strokes(editor.strokes.count))
        if density != .minimal {
            toolButton("trash", help: "Clear markup", action: editor.clear)
                .disabled(editor.strokes.isEmpty)
        }
        divider
    }

    private func swatch(_ color: ImageEditor.PenColor, selected: Bool) -> some View {
        Circle()
            .fill(Color(nsColor: color.nsColor))
            .frame(width: Size.swatch, height: Size.swatch)
            .overlay(Circle().strokeBorder(Theme.text, lineWidth: selected ? Size.swatchRing : 0).padding(-Size.swatchRingInset))
            .frame(width: Size.swatchButton.width, height: Size.swatchButton.height)
            .contentShape(Rectangle())
    }

    private var divider: some View { BarDivider() }

    private func toolButton(_ symbol: String, help: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        IconButton(symbol: symbol, isOn: isOn, help: help, action: action)
    }
}

// MARK: - AppKit canvas

/// NSScrollView gives native pinch-to-zoom and scrolling; the document view draws the image
/// and the strokes and takes the pen.
struct ImageCanvas: NSViewRepresentable {
    let editor: ImageEditor

    func makeNSView(context: Context) -> ImageScrollView {
        let canvas = ImageCanvasView(editor: editor)
        let scrollView = ImageScrollView(editor: editor)
        scrollView.documentView = canvas
        editor.scrollView = scrollView
        editor.canvas = canvas
        return scrollView
    }

    func updateNSView(_ nsView: ImageScrollView, context: Context) {}
}

final class ImageScrollView: NSScrollView {
    private let editor: ImageEditor
    /// Still at "fit": keep fitting as the window resizes.
    private var fitting = true

    init(editor: ImageEditor) {
        self.editor = editor
        super.init(frame: .zero)
        contentView = CenteringClipView()
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = 0.05
        maxMagnification = 16
        NotificationCenter.default.addObserver(
            self, selector: #selector(userMagnified), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if let place = editor.restore, bounds.width > 0, bounds.height > 0 {
            editor.restore = nil
            setZoom(place.zoom)
            let size = contentView.bounds.size
            let origin = NSPoint(x: place.middle.x - size.width / 2, y: place.middle.y - size.height / 2)
            contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: size)).origin)
            reflectScrolledClipView(contentView)
        } else if fitting {
            fit()
        }
    }

    struct Place {
        let zoom: CGFloat
        /// The point in the middle of the view, in the image.
        let middle: NSPoint
    }

    /// The zoom and what's in the middle; nil while it fits the image.
    var place: Place? {
        fitting ? nil : Place(zoom: magnification, middle: NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY))
    }

    /// Whole image visible, never enlarged past actual size.
    func fit() {
        guard let document = documentView, bounds.width > 0, bounds.height > 0 else { return }
        let size = document.frame.size
        setZoom(min(1, bounds.width / size.width, bounds.height / size.height), fitting: true)
    }

    func zoom(by factor: CGFloat) { setZoom(magnification * factor) }

    func setZoom(_ value: CGFloat, fitting: Bool = false) {
        self.fitting = fitting
        // Keep what's in the middle of the view in the middle.
        let center = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        magnification = min(max(value, minMagnification), maxMagnification)
        let size = contentView.bounds.size
        let origin = NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
        contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: size)).origin)
        reflectScrolledClipView(contentView)
        editor.zoom = magnification
        editor.shown(at: magnification, backing: window?.backingScaleFactor ?? 2)
    }

    @objc private func userMagnified() {
        fitting = false
        editor.zoom = magnification
        editor.shown(at: magnification, backing: window?.backingScaleFactor ?? 2)
    }
}

/// Centers the image while it is smaller than the view.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}

final class ImageCanvasView: NSView {
    private let editor: ImageEditor
    private var current: ImageEditor.Stroke?
    private var dragStart: NSPoint?

    init(editor: ImageEditor) {
        self.editor = editor
        super.init(frame: NSRect(origin: .zero, size: editor.image.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        editor.image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for stroke in editor.strokes { ImageEditor.draw(stroke, in: context) }
        if let current { ImageEditor.draw(current, in: context) }
    }

    func penChanged() { window?.invalidateCursorRects(for: self) }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: editor.penOn ? .crosshair : .openHand)
    }

    // MARK: Mouse: the pen draws; otherwise drag pans and double-click toggles fit / 100%.

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if editor.penOn {
            let magnification = enclosingScrollView?.magnification ?? 1
            current = .init(color: editor.color, width: 3.5 / magnification, points: [clamped(point)])
            needsDisplay = true
        } else if event.clickCount == 2, let scrollView = enclosingScrollView as? ImageScrollView {
            if abs(scrollView.magnification - 1) < 0.01 { scrollView.fit() } else { scrollView.setZoom(1) }
        } else {
            dragStart = event.locationInWindow
            NSCursor.closedHand.push()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if current != nil {
            current?.points.append(clamped(convert(event.locationInWindow, from: nil)))
            needsDisplay = true
        } else if let start = dragStart, let clip = enclosingScrollView?.contentView {
            let magnification = enclosingScrollView?.magnification ?? 1
            var origin = clip.bounds.origin
            origin.x -= (event.locationInWindow.x - start.x) / magnification
            origin.y += (event.locationInWindow.y - start.y) / magnification
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
            enclosingScrollView?.reflectScrolledClipView(clip)
            dragStart = event.locationInWindow
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let current {
            editor.strokes.append(current)
            self.current = nil
        }
        if dragStart != nil {
            dragStart = nil
            NSCursor.pop()
        }
    }

    private func clamped(_ point: NSPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), bounds.width), y: min(max(point.y, 0), bounds.height))
    }
}

extension StoryID.Viewer {
    /// A picture's canvas in the chat's viewer: the pen draws on it, a drag pans, a double click fits.
    package static let canvas = StoryID(.viewer, "canvas")
    /// The toolbar's percentage (Actual size), and the zoom it shows, as its key.
    package static let actualSize = StoryID(.viewer, "actualsize")
    package static func zoom(_ percent: Int) -> StoryID { StoryID(.viewer, "zoom", key: String(percent)) }
    /// The pen, a colour by its name (`.part(.selected)` the one picked), and the strokes drawn.
    package static let pen = StoryID(.viewer, "pen")
    package static func swatch(_ color: String) -> StoryID { StoryID(.viewer, "swatch", key: color) }
    /// A narrow toolbar's one swatch: its menu holds the colours.
    package static let penColour = StoryID(.viewer, "pencolour")
    package static func strokes(_ count: Int) -> StoryID { StoryID(.viewer, "strokes", key: String(count)) }
    /// The image tab's plain button before its action (Copy).
    package static let secondary = StoryID(.viewer, "secondary")
}
