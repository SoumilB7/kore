import AppKit
import Quartz
import SwiftUI

struct QuickLookFileView: View {
    let file: FileInfo
    let context: RendererContext

    var body: some View {
        QuickLookHost(url: file.url, reloadToken: context.reloadToken)
            .background(Theme.background)
            .onAppear {
                context.setFacts([file.type?.localizedDescription, FileEditorView.size(Int(file.size))].compactMap { $0 })
            }
    }

    static let extensions: Set<String> = ["xlsx", "xls", "docx", "doc", "pptx", "ppt", "numbers", "pages", "key", "rtf"]
}

private struct QuickLookHost: NSViewRepresentable {
    let url: URL
    let reloadToken: Int

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.shouldCloseWithWindow = true
        view.autostarts = false
        view.previewItem = url as NSURL
        RenderTiming.ready(QuickLookRenderer.id)
        context.coordinator.token = reloadToken
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url {
            context.coordinator.token = reloadToken
            view.previewItem = url as NSURL
            return
        }
        guard context.coordinator.token != reloadToken else { return }
        context.coordinator.token = reloadToken
        view.refreshPreviewItem()
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Coordinator) {
        view.close()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var token = 0
    }
}

enum QuickLookRenderer: FileRenderer {
    static let id = "quicklook"
    static let hasRaw = false

    static func matches(_ file: FileInfo) -> Bool { QuickLookFileView.extensions.contains(file.ext) }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(QuickLookFileView(file: file, context: context))
    }
}
