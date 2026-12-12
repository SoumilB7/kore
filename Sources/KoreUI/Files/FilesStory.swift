import Quartz
import AppKit
import KoreCore

extension Workspace {
    package var storyActiveFile: String? { activeFile.map { relativePath($0.path) } }

    package var storyHistoryIDs: [String] { chats.map(\.id) }
    package var storyActiveFileRaw: Bool { activeFile?.showsRaw ?? false }
    package var storyFilePaths: [String] { tabs.compactMap { $0.file?.path } }
    package var storyChatFolders: [URL] { tabs.compactMap { $0.chat?.folder } }
    package var storyTerminalsFolder: URL { terminals.folder }
    package var storyTreeRows: [String] { files.map { store in store.rows.map { store.relative($0.id) } } ?? [] }

    package func storyHasFile(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(relativePath).path)
    }

    package func storySelect(tabAt index: Int) {
        if tabs.indices.contains(index) { select(tabs[index]) }
    }

    package func storyOpenFile(_ relativePath: String) { openFile(folder.appendingPathComponent(relativePath)) }

    package var storyActiveFileDirty: Bool { activeFile?.isDirty ?? false }

    package var storyActiveFileState: String? {
        guard let file = activeFile else { return nil }
        guard file.loaded else { return "loading" }
        switch file.file.content {
        case .tooLarge(let bytes): return "too large: \(bytes)"
        case .text:
            let start = file.shownStart.map { ", the first \($0) bytes" } ?? ""
            return "text: \(file.storage.length)" + (file.readOnly ? " read-only" : "") + start
        case .image: return "image"
        case .binary: return "binary"
        case .missing: return "missing"
        case .unreadable: return "unreadable"
        }
    }

    package func storyOpenAnyway() { activeFile?.openAnyway() }

    package func storyDrop(_ paths: [String], into folder: String, copy: Bool) {
        guard let store = files else { return }
        let root = self.folder.path
        TreeActions.drop(paths.map { root + "/" + $0 }, into: folder.isEmpty ? root : root + "/" + folder, copy: copy,
                         store: store, workspace: self, undo: nil)
    }

    package func storyPressClose() { window?.performClose(nil) }

    package func storyAskTerminalClose(working: Int) async -> Bool { await TerminalPanel.confirm(working: working, in: window) }

    package func storyTabID(at index: Int) -> StoryID? {
        guard tabs.indices.contains(index) else { return nil }
        let tab = tabs[index]
        return tab.file.map { StoryID.Tabs.file(relativePath($0.path)) } ?? StoryID.Tabs.tab(tab.id)
    }

    package var storyTreeSelection: String? { files.flatMap { store in store.selection.map(store.relative) } }
    package var storyTreeHasKeys: Bool { files?.storyHasKeys ?? false }
    package var storyExplorerChosen: [String] { files.map { store in store.chosenTops.map(store.relative) } ?? [] }

    package var storyTreeSettled: Bool { (files?.fileWorks ?? 0) == 0 }

    package var storyTreeMark: String? { files.flatMap { store in store.markedFolder.map(store.relative) } }

    package func storyFileSize(_ relativePath: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(relativePath).path))?[.size] as? Int
    }

    package func storyRevealInTree(_ relativePath: String) {
        let store = filesStore()
        let path = realPath(folder.appendingPathComponent(relativePath).path)
        Task { await store.reveal(path) }
    }

    package var storyLineCount: Int? {
        guard let file = activeFile, file.isText, file.loaded else { return nil }
        return file.editor.lines.count
    }

    package func storyCanFold(line: Int) -> Bool {
        guard let editor = activeFile?.editor else { return false }
        return editor.regions.end(of: line) != nil || editor.fold(startingOn: line) != nil
    }

    package var storyFoldsReady: Bool { activeFile?.editor.regionsPending == nil }

    package func storyIsFolded(line: Int) -> Bool { activeFile?.editor.fold(startingOn: line) != nil }

    package func storyScrollEditor(toLine line: Int) {
        guard let editor = activeFile?.editor, line < editor.lines.count else { return }
        let text = editor.textView
        text.scrollRangeToVisible(NSRange(location: editor.lines.start(of: line), length: 0))
    }

    package var storyEditorScroll: CGPoint? {
        guard let file = activeFile, file.isText, file.loaded else { return nil }
        let clip = file.editor.scrollView.contentView
        return CGPoint(x: clip.bounds.origin.x - file.editor.gutter.textLeft, y: clip.bounds.origin.y)
    }

    package func storyShowRaw() { activeFile?.showsRaw = true }

    package var storyEditorWraps: Bool? { activeFile.map(\.wrap) }

    package func storyStrayPinchOverEditor() -> Bool {
        guard let file = activeFile, file.isText, file.loaded, let window = file.editor.scrollView.window else { return false }
        let clip = file.editor.scrollView.contentView
        let point = clip.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: nil)
        return PinchZoom.storySample(in: window, amount: 0, phase: .began, at: point)
            && PinchZoom.storySample(in: window, amount: 0, phase: .ended, at: point)
    }

    package func storySaveActive() { activeFile?.save() }

    package var storyEditor: StoryEditor? {
        guard let file = activeFile, file.isText, file.loaded else { return nil }
        let editor = file.editor
        let lines = editor.lines
        var hidden: [Int] = []
        for fold in editor.folds {
            let first = lines.line(at: fold.location)
            let last = lines.line(at: NSMaxRange(fold))
            if last > first { hidden += (first + 1...last).filter { editor.hiddenFold(line: $0) != nil }.map { $0 + 1 } }
        }
        let find = editor.find
        return StoryEditor(
            path: relativePath(file.path), text: file.storage.string, isDirty: file.isDirty, caretLine: file.caret.line,
            selectedText: (file.storage.string as NSString).substring(with: editor.textView.selectedRange()),
            caretShown: Self.storyCaretShown(editor),
            hiddenLines: hidden, foldCount: editor.folds.count, changedLines: editor.changes.marks.keys.sorted().map { $0 + 1 },
            find: find.isOpen
                ? StoryEditor.Find(
                    query: find.query, showsReplace: find.showReplace, label: find.countLabel,
                    matchLines: find.matches.map { lines.line(at: $0.location) + 1 })
                : nil)
    }

    private static func storyCaretShown(_ editor: CodeEditorController) -> Bool {
        let text = editor.textView
        guard text.window?.firstResponder === text, text.selectedRange().length == 0,
            let layout = text.layoutManager, let container = text.textContainer, let gutter = editor.scrollView.verticalRulerView
        else { return false }
        let caret = text.selectedRange().location
        let length = text.textStorage?.length ?? 0
        var box: NSRect
        if caret >= length, layout.extraLineFragmentRect.height > 0 {
            box = layout.extraLineFragmentRect
            box.origin.x += container.lineFragmentPadding
        } else if length > 0 {
            let after = caret < length
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: after ? caret : length - 1, length: 1), actualCharacterRange: nil)
            box = layout.boundingRect(forGlyphRange: glyphs, in: container)
            if !after { box.origin.x = box.maxX }
        } else {
            return false
        }
        box.size.width = 1
        let spot = editor.scrollView.convert(box.offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y), from: text)
        let clip = editor.scrollView.contentView.frame
        return box.height > 0 && spot.minX >= gutter.frame.maxX && spot.maxX <= clip.maxX && spot.minY >= clip.minY && spot.maxY <= clip.maxY
    }

    package var storyFileTabs: [StoryFileTab] {
        tabs.compactMap { tab in
            tab.file.map { StoryFileTab(path: relativePath($0.path), preview: tab.isPreview, active: tab.id == activeID) }
        }
    }

    package func storyOpenBoxFile(_ path: String) { openBoxFile(path, preview: false) }

    package var storyBoxFileState: String? {
        guard let file = activeFile, file.box != nil, file.loaded else { return nil }
        if let preview = file.preview, file.rendering.resolved == preview, file.rendering.showsRenderer, let id = file.rendering.renderer?.id {
            return id
        }
        switch file.boxCopy {
        case .loading: return "loading"
        case .tooLarge: return "too large"
        case .failed(let why): return why
        case nil: return file.isText ? "text" : "binary"
        }
    }

    package var storyShowsQuickLook: Bool {
        func has(_ view: NSView) -> Bool { view is QLPreviewView || view.subviews.contains(where: has) }
        return window?.contentView.map(has) ?? false
    }

    package var storyActiveRenderer: String? {
        guard let rendering = activeFile?.rendering, rendering.showsRenderer else { return nil }
        return rendering.renderer?.id
    }

    package var storyRendererFacts: [String] { activeFile?.rendering.facts ?? [] }

    func storyView<V: NSView>(_ type: V.Type) -> V? {
        func find(_ view: NSView) -> V? {
            if let match = view as? V { return match }
            for child in view.subviews { if let match = find(child) { return match } }
            return nil
        }
        return window?.contentView.flatMap(find)
    }

    package var storyPreviewSelection: (focused: Bool, markdown: String)? {
        guard let state = activeFile?.rendering.memory.current as? MarkdownState else { return nil }
        let responder = state.selection.responder
        return (responder.map { $0.window?.firstResponder === $0 } ?? false, state.selection.markdown())
    }

    package func storyPreviewPoint(run: Int, path: [Int], offset: Int) -> (NSWindow, CGPoint)? {
        guard let state = activeFile?.rendering.memory.current as? MarkdownState, run < state.runs.ids.count else { return nil }
        let (selection, entry) = (state.selection, state.runs.ids[run])
        guard let slot = selection.slots[entry]?[path], let layout = selection.layout(entry, path), let p = layout.point(at: offset),
            let view = selection.responder, let window = view.window
        else { return nil }
        return (window, view.convert(CGPoint(x: slot.frame.minX + p.x + 1, y: slot.frame.minY + p.y), to: nil))
    }

    package var storyPageMagnification: Double? { (activeFile?.rendering.memory.current as? WebPageState)?.storyMagnification }

    package func storyPageNumber(_ script: String) async -> Double? {
        guard let page = activeFile?.rendering.memory.current as? WebPageState else { return nil }
        return await page.storyNumber(script)
    }

    package func storyPageClick(_ selector: String, real: Bool) async {
        await (activeFile?.rendering.memory.current as? WebPageState)?.storyClick(selector, real: real)
    }

    package func storyDiagram(_ script: String) async -> Any? {
        await storyDiagramPage?.storyAnswer(script)
    }

    package func storyDiagramSnapshots() async -> [(image: NSImage, frame: CGRect)] {
        let current = activeFile?.rendering.memory.current
        let pages = (current as? DiagramPage).map { [$0] } ?? (current as? MarkdownState)?.diagrams.values.map { $0 } ?? []
        var shots: [(image: NSImage, frame: CGRect)] = []
        for page in pages { if let shot = await page.storySnapshot() { shots.append(shot) } }
        return shots
    }

    private var storyDiagramPage: DiagramPage? {
        let current = activeFile?.rendering.memory.current
        return current as? DiagramPage ?? (current as? MarkdownState)?.diagrams.min { $0.key < $1.key }?.value
    }

    package func storyPageShown(_ path: String? = nil) -> Bool {
        let file = path.map { path in tabs.lazy.compactMap(\.file).first { relativePath($0.path) == path } } ?? activeFile
        return (file?.rendering.memory.current as? WebPageState)?.onScreen == true
    }

    package var storyRowPlace: (row: Int, into: CGFloat)? {
        (activeFile?.rendering.memory.current as? PlacedRenderer)?.place.current
    }

    package var storyQuickOpenShown: Bool { quickOpen == .files }
    package var storyGoToLineShown: Bool { quickOpen == .line }
    package var storyEditorStatus: [String]? { activeFile.map { [$0.indent.label, $0.lineEnding.rawValue, $0.language.name] } }

    package var storySearchShown: Bool { explorerOpen && sidebar == .search }

    package var storySearch: StorySearch? {
        guard let search else { return nil }
        let hits = search.results.flatMap { file in file.hits.map { StorySearch.Hit(path: search.relative(file.path), line: $0.line) } }
        let finished = search.searched == search.text && search.outcome != .running
        return StorySearch(query: search.text, finished: finished, hits: hits)
    }

    package func storyRevealSearchHit(_ relativePath: String, line: Int) {
        guard let search else { return }
        let path = search.root + "/" + relativePath
        search.collapsed.remove(path)
        search.selection = .hit(path, line: line)
    }
}

package struct StoryEditor: Sendable, Equatable {
    package let path: String
    package let text: String
    package let isDirty: Bool
    package let caretLine: Int
    package let selectedText: String
    package let caretShown: Bool
    package let hiddenLines: [Int]
    package let foldCount: Int
    package let changedLines: [Int]
    package let find: Find?

    package struct Find: Sendable, Equatable {
        package let query: String
        package let showsReplace: Bool
        package let label: String
        package let matchLines: [Int]
    }
}

package struct StoryFileTab: Sendable, Equatable {
    package let path: String
    package let preview: Bool
    package let active: Bool

    package init(path: String, preview: Bool, active: Bool) {
        self.path = path
        self.preview = preview
        self.active = active
    }
}

package struct StorySearch: Sendable, Equatable {
    package struct Hit: Sendable, Hashable, CustomStringConvertible {
        package let path: String
        package let line: Int

        package init(path: String, line: Int) {
            self.path = path
            self.line = line
        }

        package var description: String { "\(path):\(line)" }
    }

    package let query: String
    package let finished: Bool
    package let hits: [Hit]
}
