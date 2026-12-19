import AppKit
import KoreCore
import SwiftUI

struct MarkdownView: View {
    let text: String
    var streaming = false
    var key: String?
    var math = false

    var body: some View {
        let document = MarkdownCache.shared.document(key ?? "text:" + text)
        let settled = streaming ? MarkdownParser.settled(text) : text[...]
        let extracted = math ? MarkdownMath.extract(String(settled)) : nil
        document.update(extracted.map { $0.text[...] } ?? settled)
        var blocks = document.blocks
        if streaming, blocks.last?.isOpen == true { blocks.removeLast() }
        return MarkdownBlocks(blocks: blocks, listDepth: 0, path: [])
            .environment(\.markdownFormulas, extracted.flatMap { $0.formulas.isEmpty ? nil : $0.formulas })
    }
}

private struct MarkdownBlocks: View {
    let blocks: [MarkdownBlock]
    let listDepth: Int
    let path: [Int]

    var body: some View {
        if blocks.count == 1 {
            MarkdownBlockView(block: blocks[0], listDepth: listDepth, path: path + [0])
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                    MarkdownBlockView(block: block, listDepth: listDepth, path: path + [index])
                        .padding(.top, index == 0 ? 0 : gap(blocks[index - 1], block))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func gap(_ above: MarkdownBlock, _ below: MarkdownBlock) -> CGFloat {
        max(margin(above), margin(below))
    }

    private func margin(_ block: MarkdownBlock) -> CGFloat {
        switch block.kind {
        case .heading: Markdown.headingGap
        case .paragraph: Markdown.paragraphGap
        case .list: listDepth > 0 ? 0 : Markdown.listGap
        case .code, .quote, .table: Markdown.blockGap
        case .rule: Markdown.ruleGap
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let listDepth: Int
    let path: [Int]
    @Environment(\.markdownFormulas) private var formulas

    var body: some View {
        if case .paragraph(let text) = block.kind, let formulas, let tex = MarkdownMath.displayed(String(text.characters), in: formulas) {
            MathBlock(tex: tex, size: TextStyle.Notebook.mathSize)
        } else {
            kind
        }
    }

    @ViewBuilder private var kind: some View {
        switch block.kind {
        case .heading(let level, let text):
            RunText(text: text)
                .font(TextStyle.heading(level))
                .foregroundStyle(Theme.text)
                .selectableText(path, text, .heading(level))
                .fixedSize(horizontal: false, vertical: true)
        case .paragraph(let text):
            RunText(text: text)
                .font(TextStyle.body)
                .foregroundStyle(Theme.text)
                .lineSpacing(TextStyle.leading)
                .selectableText(path, text, .running)
                .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let text):
            MarkdownCodeBlock(text: text, language: block.isOpen ? .plain : Language.named(language), path: path)
        case .list(let list):
            MarkdownListView(list: list, depth: listDepth, path: path)
        case .quote(let blocks):
            MarkdownBlocks(blocks: blocks, listDepth: 0, path: path)
                .padding(Inset.quote)
                .background(Theme.quoteFill, in: RoundedRectangle(cornerRadius: Radius.chip))
                .padding(.leading, Markdown.quoteIndent)
        case .table(let table):
            MarkdownTableView(table: table, path: path)
        case .rule:
            Rectangle()
                .fill(Theme.rule)
                .frame(height: Stroke.hairline)
        }
    }
}

private struct MarkdownCodeBlock: View {
    let text: String
    let language: Language
    let path: [Int]

    var body: some View {
        CopyBelow(id: StoryID.Transcript.code(path), text: { [text] in text }) {
            SidewaysWhenWide(fade: true) {
                code
                    .font(TextStyle.code)
                    .foregroundStyle(Theme.text)
                    .selectableText(path, text, .code)
                    .fixedSize()
                    .padding(Inset.codeBlock)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.codeBlock, in: RoundedRectangle(cornerRadius: Radius.chip))
        }
    }

    private var code: Text {
        language.family == .plain ? Text(text) : Text(SyntaxText.attributed(text, language))
    }
}

private struct CopyBelow<Block: View>: View {
    let id: StoryID
    let text: () -> String
    @ViewBuilder let block: Block
    @StateObject private var hovered = Local(false)
    @StateObject private var copied = Local(false)
    static var resting: Double { 0.45 }
    @StateObject private var past = Local(CGFloat(0))

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            block
            HStack(spacing: 0) {
                IconButton(symbol: copied.value ? "checkmark" : "doc.on.doc", kind: .mini, font: Chrome.label, help: "Copy") {
                    copyToBoard(text, copied)
                }
                .opacity(hovered.value || copied.value ? 1 : Self.resting)
                .storyID(id.part(.copy))
                .padding(.trailing, past.value)
            }
            .frame(height: Size.MessageActions.row)
        }
        .background(VisibleRightEdge(active: hovered.value, keep: Size.MessageActions.row * 2) { if past.value != $0 { past.value = $0 } })
        .contentShape(Rectangle())
        .onHover { hovered.value = $0 }
        .storyID(id)
        .storyAction(id.part(.hover)) { hovered.value = true }
        .accessibilityActions {
            Button("Copy") { copyToBoard(text, copied) }
        }
    }
}

private struct CopyByCorner<Block: View>: View {
    let id: StoryID
    let text: () -> String
    let html: () -> String
    @ViewBuilder let block: Block
    @Environment(\.transcriptSelection) private var selection
    @StateObject private var hovered = Local(false)
    @StateObject private var held = Local(false)
    @StateObject private var copied = Local(false)
    @StateObject private var past = Local(CGFloat(0))
    @StateObject private var room = Local(CGFloat(0))

    var body: some View {
        let shown = hovered.value || held.value
        block
            .overlay(alignment: .topTrailing) {
                if shown { chip }
            }
            .background(
                VisibleRightEdge(active: shown, keep: Size.MessageActions.row * 2, room: { if room.value != $0 { room.value = $0 } }) {
                    if past.value != $0 { past.value = $0 }
                }
            )
            .onHover { hovered.value = $0 }
            .storyID(id)
            .storyAction(id.part(.hover)) { hovered.value = true }
            .accessibilityActions { Button("Copy") { copyToBoard(text, copied, html: html) } }
    }

    private var chip: some View {
        let size = Size.MessageActions.button
        let gap = HitTarget.reach(width: size, height: size).leading
        let beside = past.value == 0 && room.value >= size + gap
        return IconButton(symbol: copied.value ? "checkmark" : "doc.on.doc", kind: .mini, font: Chrome.label, help: "Copy") {
            copyToBoard(text, copied, html: html)
        }
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
        .storyID(id.part(.copy))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TranscriptSelection.space)) } action: { [selection, raw = id.raw] in
            selection?.blocker(raw, $0)
        }
        .onDisappear { [selection, raw = id.raw] in selection?.blocker(raw, nil) }
        .onHover { held.value = $0 }
        .padding(beside ? .leading : .bottom, gap)
        .padding(.trailing, beside ? 0 : past.value)
        .frame(width: beside ? 0 : nil, alignment: .leading)
        .frame(height: beside ? nil : 0, alignment: .bottom)
    }
}

@MainActor
private func copyToBoard(_ text: () -> String, _ copied: Local<Bool>, html: (() -> String)? = nil) {
    let board = TranscriptSelection.pasteboard
    board.clearContents()
    board.setString(text(), forType: .string)
    if let html { board.setString(html(), forType: .html) }
    copied.value = true
    Task {
        try? await Task.sleep(for: .seconds(Motion.copied))
        copied.value = false
    }
}

private struct VisibleRightEdge: NSViewRepresentable {
    let active: Bool
    let keep: CGFloat
    var room: ((CGFloat) -> Void)? = nil
    let past: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.keep = keep
        view.report = past
        view.reportRoom = room
        view.active = active
    }

    final class Probe: NSView {
        var keep: CGFloat = 0
        var report: (CGFloat) -> Void = { _ in }
        var reportRoom: ((CGFloat) -> Void)?
        var active = false {
            didSet {
                guard active != oldValue else { return }
                watch()
                measure()
            }
        }
        private var observers: [NSObjectProtocol] = []
        private weak var postingFor: NSClipView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            watch()
            measure()
        }

        private func watch() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            postingFor?.postsBoundsChangedNotifications = false
            postingFor = nil
            guard active, window != nil, let scroll = enclosingScrollView else { return }
            let clip = scroll.contentView
            if !clip.postsBoundsChangedNotifications {
                clip.postsBoundsChangedNotifications = true
                postingFor = clip
            }
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measure() }
                })
            }
            observers.append(NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.measure() }
            })
        }

        private func measure() {
            guard active, let scroll = enclosingScrollView, let document = scroll.documentView else {
                report(0)
                reportRoom?(0)
                return
            }
            let edge = convert(bounds, to: document).maxX
            let rail = (Size.railWidth + Size.railInset) / max(scroll.magnification, 1)
            let visible = scroll.documentVisibleRect.maxX - (edge > scroll.documentVisibleRect.maxX - rail ? rail : 0)
            report(max(0, min(edge - visible, bounds.width - keep)).rounded())
            reportRoom?(max(0, scroll.documentVisibleRect.maxX - rail - edge).rounded(.down))
        }

    }
}

extension MarkdownTable {
    func copyText() -> String { Clip(lo: nil, hi: nil).markdownTable(self, [0]) }

    func copyHTML() -> String { Clip(lo: nil, hi: nil).htmlTable(self, [0]) }
}

private struct SidewaysWhenWide<Content: View>: View {
    var fade = false
    var id: StoryID?
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content.fixedSize(horizontal: true, vertical: false)
            if fade {
                ScrollView(.horizontal) { content.padding(.trailing, Size.tabFade) }
                    .scrollBounceBehavior(.basedOnSize)
                    .mask {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: Size.tabFade)
                        }
                    }
                    .storyID(id?.part(.sideways))
            } else {
                ScrollView(.horizontal) { content }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

private struct MarkdownListView: View {
    let list: MarkdownList
    let depth: Int
    let path: [Int]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(list.items.indices, id: \.self) { index in
                let item = list.items[index]
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    marker(index, item)
                        .frame(width: Markdown.listIndent - Markdown.markerGap, alignment: .trailing)
                        .padding(.trailing, Markdown.markerGap)
                    if item.blocks.isEmpty {
                        Text(" ").font(TextStyle.body)
                    } else {
                        MarkdownBlocks(blocks: item.blocks, listDepth: depth + 1, path: path + [index])
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func marker(_ index: Int, _ item: MarkdownList.Item) -> some View {
        if let checked = item.task {
            RoundedRectangle(cornerRadius: Radius.checkbox)
                .strokeBorder(Theme.timelineLine, lineWidth: Stroke.hairline)
                .frame(width: Size.checkbox, height: Size.checkbox)
                .overlay {
                    if checked {
                        Text("✓").font(TextStyle.caption).foregroundStyle(Theme.text)
                    }
                }
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - Stroke.emphasis }
        } else {
            Text(list.ordered ? "\(list.start + index)." : Self.bullets[min(depth, Self.bullets.count - 1)])
                .font(TextStyle.body)
                .foregroundStyle(Theme.text)
        }
    }

    private static let bullets = ["•", "◦", "▪"]
}

private struct MarkdownTableView: View {
    let table: MarkdownTable
    let path: [Int]

    private var columns: Int { max(table.header.count, table.rows.map(\.count).max() ?? 0) }

    var body: some View {
        CopyByCorner(id: StoryID.Transcript.table(path), text: { [table] in table.copyText() }, html: { [table] in table.copyHTML() }) { grid }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var grid: some View {
        SidewaysWhenWide(fade: true, id: StoryID.Transcript.table(path)) {
            Grid(horizontalSpacing: Stroke.hairline, verticalSpacing: Stroke.hairline) {
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        cell(column < table.header.count ? table.header[column] : AttributedString(), header: true, at: [0, column])
                    }
                }
                ForEach(table.rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(0..<columns, id: \.self) { column in
                            let cells = table.rows[row]
                            cell(column < cells.count ? cells[column] : AttributedString(), header: false, at: [row + 1, column])
                        }
                    }
                }
            }
            .padding(Stroke.hairline)
            .background(Theme.tableRule)
        }
    }

    private func cell(_ text: AttributedString, header: Bool, at cell: [Int]) -> some View {
        RunText(text: text)
            .font(TextStyle.body)
            .bold(header)
            .foregroundStyle(Theme.text)
            .selectableText(path + cell, text, .cell(header: header))
            .padding(Inset.tableCell)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: header ? .center : .leading)
            .background(Theme.background)
    }
}

// A SwiftUI link is a text responder; changing under the transparent titlebar makes AppKit's region pass throw.
private struct RunText: View {
    let text: AttributedString
    @Environment(\.transcriptSelection) private var selection
    @Environment(\.selectionEntry) private var entry
    @Environment(\.openURL) private var openURL
    @Environment(\.markdownFormulas) private var formulas

    var body: some View {
        if let formulas, text.characters.contains(MarkdownMath.inline) {
            MathRunText(text: text, formulas: formulas)
        } else if selection != nil, entry != nil, text.runs.contains(where: { $0.link != nil }) {
            let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0) } }
            Text(Self.unlinked(text))
                .accessibilityAddTraits(.isLink)
                .accessibilityActions {
                    ForEach(links.indices, id: \.self) { index in
                        Button("Open \(links[index].0)") { openURL(links[index].1) }
                    }
                }
        } else {
            Text(text)
        }
    }

    static func unlinked(_ text: AttributedString) -> AttributedString {
        var drawn = text
        for run in text.runs where run.link != nil { drawn[run.range].link = nil }
        return drawn
    }
}
