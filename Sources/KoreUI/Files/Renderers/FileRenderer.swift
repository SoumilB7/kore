import Foundation
import KoreCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor protocol FileRenderer {
    static var id: String { get }
    static func matches(_ file: FileInfo) -> Bool
    static var hasRaw: Bool { get }
    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView
}

struct FileInfo: Sendable, Equatable {
    let url: URL
    let type: UTType?
    let size: Int64
    let head: Data

    static let headLength = 8192

    var ext: String { url.pathExtension.lowercased() }

    func conforms(to type: UTType) -> Bool { self.type?.conforms(to: type) ?? false }

    var isText: Bool { TextDecoding.isText(head: head) }

    nonisolated static func read(_ url: URL) -> FileInfo {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey])
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
        let head = FileBytes.head(url, headLength) ?? Data()
        return FileInfo(url: url, type: type, size: FileBytes.size(url) ?? 0, head: head)
    }
}

struct RendererContext {
    var reloadToken: Int
    var folder: URL
    var openURL: (URL) -> Void
    var follow: (_ link: URL, _ base: URL) -> Void = { _, _ in }
    var zoom: CGFloat
    var memory: RendererMemory
    var setFacts: ([String]) -> Void = { _ in }
    var failed: (_ reason: String, _ line: Int?) -> Void = { _, _ in }
    var showSource: () -> Void = {}
    var openAsText: () -> Void = {}
    var takeFocus: () -> Bool = { false }
    var readNear: (@MainActor (URL) async -> Data?)? = nil
    weak var document: FileDocument?
    var askTrust: () async -> Void = {}
}

@MainActor final class RendererMemory {
    private var kept: AnyObject?

    func state<State: AnyObject>(_ make: () -> State) -> State {
        if let kept = kept as? State { return kept }
        let made = make()
        kept = made
        return made
    }

    var current: AnyObject? { kept }
}

@MainActor enum Renderers {
    static let all: [any FileRenderer.Type] = [
        MarkdownRenderer.self,
        DelimitedRenderer.self,
        JSONRenderer.self,
        NotebookRenderer.self,
        MermaidRenderer.self,
        HTMLRenderer.self,
        SVGRenderer.self,
        PDFRenderer.self,
        QuickLookRenderer.self,
        ImageRenderer.self,
        MediaRenderer.self,
        HexRenderer.self,
    ]

    static func renderer(for file: FileInfo) -> (any FileRenderer.Type)? {
        all.first { $0.matches(file) }
    }
}

@MainActor @Observable
final class FileRendering {
    private(set) var info: FileInfo?
    private(set) var renderer: (any FileRenderer.Type)?
    private(set) var resolved: URL?
    var showsRaw: Bool {
        get { raw }
        set {
            guard newValue != raw else { return }
            if let handover, !handover(newValue) { return }
            raw = newValue
            if !newValue { failure = nil }
        }
    }
    private var raw = false
    @ObservationIgnored var handover: ((_ toRaw: Bool) -> Bool)?
    var facts: [String] = []
    var failure: Failure?
    @ObservationIgnored let memory = RendererMemory()
    @ObservationIgnored var focusPending = false

    struct Failure: Equatable {
        let reason: String
        let line: Int?
    }

    var showsRenderer: Bool {
        guard let renderer else { return false }
        return !renderer.hasRaw || !showsRaw
    }

    var hasToggle: Bool { renderer?.hasRaw == true }

    func resolve(_ url: URL) async {
        guard resolved != url else { return }
        RenderTiming.begin()
        let info = await FileBytes.off { FileInfo.read(url) }
        self.info = info
        renderer = Renderers.renderer(for: info)
        resolved = url
    }

    func refresh() async {
        guard let url = resolved else { return }
        let info = await FileBytes.off { FileInfo.read(url) }
        self.info = info
        let next = Renderers.renderer(for: info)
        if next?.id != renderer?.id { renderer = next }
    }
}
