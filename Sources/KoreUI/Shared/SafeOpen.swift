import AppKit
import KoreCore
import UniformTypeIdentifiers

enum SafeOpen {
    enum Source { case chat, document }

    enum Step: Equatable {
        case web(URL)
        case file(URL, line: Int?)
        case folder(URL)
        case outside(URL, line: Int?, directory: Bool)
        case other(URL)
        case missing(String)
    }

    static let web: Set<String> = ["http", "https", "mailto"]

    static func step(_ url: URL, base: URL?, folder: URL?) -> Step {
        let scheme = url.scheme?.lowercased()
        if let scheme, web.contains(scheme) { return .web(url) }
        switch ChatLink(url, folder: base) {
        case .file(let file, let line):
            return inside(file, folder) ? .file(file, line: line) : .outside(file, line: line, directory: false)
        case .folder(let directory):
            return inside(directory, folder) ? .folder(directory) : .outside(directory, line: nil, directory: true)
        case .system:
            if scheme == nil || scheme == "file" || pathLike(url) {
                return .missing(url.isFileURL ? url.path(percentEncoded: false) : url.absoluteString)
            }
            return .other(url)
        }
    }

    private static func pathLike(_ url: URL) -> Bool {
        guard let scheme = url.scheme, scheme.contains("."), let rest = (url as NSURL).resourceSpecifier else { return false }
        return rest.split(separator: ":", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    static func inside(_ url: URL, _ folder: URL?) -> Bool {
        guard let folder else { return false }
        let root = realPath(folder.path), path = realPath(url.path)
        return path == root || path.hasPrefix(root + "/")
    }

    static func app(for url: URL) -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    static func otherQuestion(_ url: URL, app: String) -> (title: String, detail: String) {
        ("Open this link in \(app)?", String(url.absoluteString.prefix(2000)))
    }

    static func runs(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        if launchers.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext),
            [.application, .applicationBundle, .executable, .script, .bundle].contains(where: type.conforms(to:))
        {
            return true
        }
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return false }
        let mode = info.st_mode & S_IFMT
        return mode == S_IFDIR ? ext == "app" : mode == S_IFREG && info.st_mode & 0o111 != 0
    }

    private static let launchers: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "scpt", "scptd", "applescript", "jar", "pkg", "mpkg",
        "prefpane", "saver", "webloc", "inetloc", "fileloc", "url",
    ]

    static func defaultAppTitle(_ file: URL?) -> String {
        guard let file, runs(file) else { return "Open with Default App" }
        return "Run in \(app(for: file) ?? "Its App")…"
    }

    @MainActor static func openWithDefaultApp(_ file: URL, in window: NSWindow?, opened: @escaping (URL) -> Void = { StoryHost.open($0) }) {
        guard runs(file) else { return opened(file) }
        let app = Self.app(for: file) ?? "its app"
        Task { @MainActor in
            guard await KoreAsk.confirm(
                "Run “\(file.lastPathComponent)” in \(app)?", detail: "It runs as a program on this Mac: run it only if you trust it.\n\(file.path)",
                yes: "Run", danger: true, cancelFirst: true, key: "safe-open-run", in: window)
            else { return }
            opened(file)
        }
    }
}

extension Workspace {
    func follow(_ url: URL, base: URL?, source: SafeOpen.Source) {
        let step = SafeOpen.step(url, base: base ?? folder, folder: folder)
        UILog.event("link-open", ["step": Self.stepName(step), "from": source == .chat ? "chat" : "file"])
        switch step {
        case .web(let url):
            system(url)
        case .file(let file, let line):
            inKore(url) { self.openFile(file, preview: true, select: line.map { FileDocument.Place(line: $0, columns: 0..<0) }) }
        case .folder(let directory):
            inKore(url) { self.showInExplorer(directory) }
        case .outside(let target, let line, let directory):
            let go = { [weak self] in
                guard let self else { return }
                if directory {
                    if StoryHost.installed { TranscriptSelection.opened.append(url) }
                    StoryHost.reveal([target])
                } else {
                    self.inKore(url) { self.openFile(target, preview: true, select: line.map { FileDocument.Place(line: $0, columns: 0..<0) }) }
                }
            }
            guard source == .document else { return go() }
            let window = window
            Task { @MainActor in
                guard await KoreAsk.confirm(
                    directory ? "Show a folder outside this one?" : "Open a file outside this folder?", detail: target.path,
                    yes: directory ? "Show in Finder" : "Open in Kore", cancelFirst: true, key: "safe-open-outside", in: window)
                else { return }
                go()
            }
        case .other(let url):
            let window = window
            Task { @MainActor [weak self] in
                guard let app = SafeOpen.app(for: url) else {
                    return await KoreAsk.tell("No app opens this link.", detail: String(url.absoluteString.prefix(2000)), key: "safe-open-other", in: window)
                }
                let question = SafeOpen.otherQuestion(url, app: app)
                guard await KoreAsk.confirm(question.title, detail: question.detail, yes: "Open", danger: true, cancelFirst: true, key: "safe-open-other", in: window)
                else { return }
                self?.system(url)
            }
        case .missing:
            break
        }
    }

    static func followAnywhere(_ url: URL) {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let workspace = all.allObjects.first(where: { !$0.isClosed && $0.window === window }) {
            return workspace.openLink(url, from: nil)
        }
        if SafeOpen.web.contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
    }

    private func system(_ url: URL) {
        if StoryHost.installed { TranscriptSelection.opened.append(url) } else { NSWorkspace.shared.open(url) }
    }

    private func inKore(_ url: URL, _ open: () -> Void) {
        if StoryHost.installed {
            TranscriptSelection.opened.append(url)
            TranscriptSelection.openedInKore.append(url)
        }
        open()
    }

    private func showInExplorer(_ directory: URL) {
        explorerOpen = true
        sidebar = .explorer
        let store = filesStore()
        let path = realPath(directory.path)
        Task {
            await store.reveal(path)
            store.expand(path)
        }
    }

    private static func stepName(_ step: SafeOpen.Step) -> String {
        switch step {
        case .web: "web"
        case .file: "file"
        case .folder: "folder"
        case .outside: "outside"
        case .other: "other"
        case .missing: "missing"
        }
    }
}
