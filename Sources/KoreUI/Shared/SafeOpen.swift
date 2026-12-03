import AppKit
import KoreCore
import UniformTypeIdentifiers

/// Where a clicked link goes, one policy for every link Kore shows: a chat's, a Markdown
/// preview's, a notebook's cells and outputs, an HTML page's and a PDF's (the file audit's
/// H3, H4, M1, M2; the owner via Kore-main, 2026-12-03). Kore never runs what a link names.
/// - http, https and mailto: the browser or Mail.
/// - A file in the window's folder: its Kore tab (at the line the link names); a folder there:
///   the explorer. A file Kore shows is only ever read, so a script or an app's insides show as
///   text.
/// - Outside the folder: a chat's link opens the file in Kore, or shows the folder in Finder
///   (selected, never opened); a file's own link asks first, naming the path.
/// - Any other scheme (`smb:`, `vnc:`, an app's own): one Kore confirm naming the exact link and
///   the app it goes to; nothing when no app takes it.
/// Each comes from a click: a link view's own (SwiftUI, PDFKit, the transcript's selection), or a
/// web page's, which counts only right after a real click in it (`GestureWebView`).
enum SafeOpen {
    /// Who wrote the link: Kore's own chats (outside files open), or a file being shown.
    enum Source { case chat, document }

    enum Step: Equatable {
        /// http, https or mailto.
        case web(URL)
        /// A file in the folder; a folder in it.
        case file(URL, line: Int?)
        case folder(URL)
        /// A file or folder that's there, outside the folder.
        case outside(URL, line: Int?, directory: Bool)
        /// Any other scheme: asked first.
        case other(URL)
        /// A path that isn't there.
        case missing(String)
    }

    static let web: Set<String> = ["http", "https", "mailto"]

    /// Where `url` goes: a relative path is `base`'s (the chat's folder, the file's own folder),
    /// and "in the folder" is by real paths under `folder` (links out of it don't pass as in it).
    static func step(_ url: URL, base: URL?, folder: URL?) -> Step {
        let scheme = url.scheme?.lowercased()
        if let scheme, web.contains(scheme) { return .web(url) }
        switch ChatLink(url, folder: base) {
        case .file(let file, let line):
            return inside(file, folder) ? .file(file, line: line) : .outside(file, line: line, directory: false)
        case .folder(let directory):
            return inside(directory, folder) ? .folder(directory) : .outside(directory, line: nil, directory: true)
        case .system:
            // A path that isn't there: a file one, or one that reads as a scheme (`notes.md:12`).
            if scheme == nil || scheme == "file" || pathLike(url) {
                return .missing(url.isFileURL ? url.path(percentEncoded: false) : url.absoluteString)
            }
            return .other(url)
        }
    }

    /// `notes.md:12`, `a.swift:4:2`: a file name and a line, which URL reads as a scheme.
    private static func pathLike(_ url: URL) -> Bool {
        guard let scheme = url.scheme, scheme.contains("."), let rest = (url as NSURL).resourceSpecifier else { return false }
        return rest.split(separator: ":", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// Under `folder`, by real paths.
    static func inside(_ url: URL, _ folder: URL?) -> Bool {
        guard let folder else { return false }
        let root = realPath(folder.path), path = realPath(url.path)
        return path == root || path.hasPrefix(root + "/")
    }

    /// The app the system would hand `url` to, by name; nil when none takes it.
    static func app(for url: URL) -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    /// The confirm's words for a link of another scheme: the app it goes to, and the link itself
    /// whole (its text in the chat may read as anything).
    static func otherQuestion(_ url: URL, app: String) -> (title: String, detail: String) {
        ("Open this link in \(app)?", String(url.absoluteString.prefix(2000)))
    }

    // MARK: Open with Default App

    /// What the system's open would run as a program rather than show: an app or installer,
    /// a script Terminal or a launcher runs, an executable, a link file (it opens what it names).
    static func runs(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        if launchers.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext),
            [.application, .applicationBundle, .executable, .script, .bundle].contains(where: type.conforms(to:))
        {
            return true
        }
        // An executable file opens in Terminal and runs.
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return false }
        let mode = info.st_mode & S_IFMT
        return mode == S_IFDIR ? ext == "app" : mode == S_IFREG && info.st_mode & 0o111 != 0
    }

    private static let launchers: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "scpt", "scptd", "applescript", "jar", "pkg", "mpkg",
        "prefpane", "saver", "webloc", "inetloc", "fileloc", "url",
    ]

    /// The default-app action's words: "Run in Terminal…" for what it would run (the file
    /// audit's L9), else "Open with Default App".
    static func defaultAppTitle(_ file: URL?) -> String {
        guard let file, runs(file) else { return "Open with Default App" }
        return "Run in \(app(for: file) ?? "Its App")…"
    }

    /// The default-app action: a file its app only shows opens at once; one it would run asks
    /// first, naming the file, the app and the path.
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
    /// A link clicked in a chat or a file this window shows (`SafeOpen`). `base` is where a
    /// relative link starts. Under storylines the system gets nothing: what's handed to it is
    /// noted in `TranscriptSelection.opened`, and what Kore opened itself in `openedInKore` too.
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

    /// A link no view took itself: the key window's, as its chats' are; with no window, the web
    /// only.
    static func followAnywhere(_ url: URL) {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let workspace = all.allObjects.first(where: { !$0.isClosed && $0.window === window }) {
            return workspace.openLink(url, from: nil)
        }
        if SafeOpen.web.contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
    }

    /// Handed to the system: the browser or Mail, or the app a confirmed link names.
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

    /// A folder in the window's own: the explorer, at it.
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
