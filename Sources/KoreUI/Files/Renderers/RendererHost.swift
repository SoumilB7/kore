import LinkProtocol
import SwiftUI

struct RendererHost<Fallback: View>: View {
    let document: FileDocument
    let workspace: Workspace
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        let rendering = document.rendering
        VStack(spacing: 0) {
            if document.box != nil, !document.loaded || document.preview == nil {
                if document.loaded {
                    fallback().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear.onAppear { document.loadIfNeeded() }
                }
            } else if rendering.resolved != document.renderURL {
                Color.clear
            } else if rendering.showsRenderer, let renderer = rendering.renderer, let info = rendering.info {
                renderer.makeView(info, context: context)
                    .id(renderer.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !rendering.facts.isEmpty {
                    Rule()
                    RendererFacts(facts: rendering.facts)
                }
            } else {
                if let failure = rendering.failure {
                    RendererNotice(message: failure.reason, action: ("Show Preview", { rendering.showsRaw = false }))
                }
                fallback()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear {
                        document.loadIfNeeded()
                        if let line = rendering.failure?.line { goTo(line) }
                    }
            }
        }
        .task(id: document.renderURL) { await rendering.resolve(document.renderURL) }
        .task(id: document.revision) { if document.revision > 0 { await rendering.refresh() } }
    }

    private var context: RendererContext {
        let workspace = workspace
        let rendering = document.rendering
        let document = document
        let rendererID = rendering.renderer?.id
        var context = RendererContext(
            reloadToken: document.revision, folder: workspace.folder,
            openURL: { url in
                if document.box != nil {
                    if let path = Self.boxPath(url, near: document, in: workspace) { workspace.openBoxFile(path, preview: true) }
                    return
                }
                workspace.openFile(url, preview: true)
            }, zoom: Zoom.shared.scale, memory: rendering.memory,
            setFacts: { facts in if rendering.facts != facts { rendering.facts = facts } },
            failed: { reason, line in
                rendering.showsRaw = true
                rendering.failure = .init(reason: reason, line: line)
            },
            showSource: { rendering.showsRaw = true },
            openAsText: {
                rendering.showsRaw = true
                document.loadIfNeeded()
                document.openAnyway()
            },
            takeFocus: { [weak workspace, weak document, weak rendering] in
                guard let workspace, let document, let rendering,
                    workspace.activeFile === document, rendering.showsRenderer,
                    let rendererID, rendering.renderer?.id == rendererID,
                    rendering.resolved == document.renderURL
                else { return false }
                defer { rendering.focusPending = false }
                return rendering.focusPending
            },
            readNear: Self.boxReader(document, in: workspace))
        context.document = document
        context.askTrust = { [weak workspace] in await workspace?.askTrust(again: true) }
        context.follow = { [weak workspace] link, base in
            guard let workspace else { return }
            guard document.box != nil else { return workspace.follow(link, base: base, source: .document) }
            let scheme = link.scheme?.lowercased()
            if scheme == nil || scheme == "file" {
                let path = link.path(percentEncoded: false)
                guard !path.isEmpty else { return }
                let target = path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
                if let found = Self.boxPath(target, near: document, in: workspace) { workspace.openBoxFile(found, preview: true) }
            } else if case .missing = SafeOpen.step(link, base: nil, folder: nil) {
                return
            } else {
                workspace.follow(link, base: nil, source: .document)
            }
        }
        return context
    }

    static func boxReader(_ document: FileDocument, in workspace: Workspace) -> (@MainActor (URL) async -> Data?)? {
        guard let box = document.box else { return nil }
        let read = box.read
        return { [weak workspace, weak document] (url: URL) async -> Data? in
            guard let workspace, let document, let path = boxPath(url, near: document, in: workspace) else { return nil }
            guard case .success(let file) = await read(path, nil) else { return nil }
            return file.image ?? file.text.map { Data($0.utf8) }
        }
    }

    static func boxPath(_ url: URL, near document: FileDocument, in workspace: Workspace) -> String? {
        guard let file = document.box, let box = workspace.box else { return nil }
        let path = url.standardizedFileURL.path
        let folder = (file.path as NSString).deletingLastPathComponent
        let found: String
        if let copy = document.preview?.deletingLastPathComponent().standardizedFileURL.path, path.hasPrefix(copy + "/") {
            found = LinkFiles.normalised(folder + "/" + path.dropFirst(copy.count + 1))
        } else if path.hasPrefix(box.folderURL.standardizedFileURL.path + "/") {
            found = box.boxPath(url)
        } else {
            found = LinkFiles.normalised(path)
        }
        return found.hasPrefix(box.folder + "/") ? found : nil
    }

    private func goTo(_ line: Int) {
        let editor = document.editor
        DispatchQueue.main.async { editor.goTo(line: line) }
    }
}

struct RendererToggle: View {
    let document: FileDocument

    var body: some View {
        if document.rendering.hasToggle {
            PreviewSourceSwitch(rendering: document.rendering)
                .storyID(StoryID.Editor.rendererToggle, press: { document.rendering.showsRaw.toggle() })
        }
    }
}
