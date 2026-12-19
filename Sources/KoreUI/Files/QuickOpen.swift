import KoreCore
import SwiftUI

enum QuickOpenMode: Equatable {
    case files
    case line
}

struct QuickOpenView: View {
    let workspace: Workspace
    let mode: QuickOpenMode
    let maxWidth: CGFloat
    @StateObject private var query = Local("")
    @StateObject private var found = QuickOpenList()
    @FocusState private var focused: Bool

    private typealias Match = QuickOpenList.Match

    private var lineMode: Bool { mode == .line || query.value.hasPrefix(":") }

    private var root: String { workspace.box?.folder ?? workspace.filesStore().root }

    private func search() {
        found.search(lineMode ? nil : query.value, recent: workspace.recentFiles.map(workspace.relativePath))
    }

    var body: some View {
        let list = lineMode ? [] : found.matches
        VStack(spacing: 0) {
            TextField("", text: $query.value, prompt: Text(placeholder).foregroundStyle(Theme.tertiary))
                .storyID(StoryID.QuickOpen.field)
                .textFieldStyle(.plain)
                .font(Chrome.body)
                .foregroundStyle(Theme.text)
                .focused($focused)
                .padding(.horizontal, Space.xl)
                .frame(height: Size.QuickOpen.field)
                .onSubmit { submit(list) }
                .onExitCommand { close() }
                .onKeyPress(.downArrow) {
                    found.move(1)
                    PointerGate.keyed()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    found.move(-1)
                    PointerGate.keyed()
                    return .handled
                }
            if !lineMode {
                Rule()
                rows(list)
            }
        }
        .frame(width: min(Size.QuickOpen.width, maxWidth))
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .onAppear {
            if mode == .line { query.value = ":" }
            search()
            focused = true
            PointerGate.keyed()
        }
        .task {
            guard workspace.box == nil else { return }
            found.listed(await FileIndex.files(in: URL(fileURLWithPath: root)))
        }
        .task(id: query.value) {
            guard let box = workspace.box, !lineMode else { return }
            let typed = query.value.trimmingCharacters(in: .whitespaces)
            guard !typed.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, case .success(let hits) = await box.connection.search(root, typed, text: false, max: 300, pages: nil) else { return }
            found.listed(hits.hits.map { $0.path.hasPrefix(root + "/") ? String($0.path.dropFirst(root.count + 1)) : $0.path }, for: typed)
        }
        .onChange(of: query.value) {
            search()
            PointerGate.keyed()
        }
    }

    private var placeholder: String {
        if lineMode {
            let count = workspace.activeFile?.editor.lines.count ?? 0
            return count > 0 ? "Go to line 1–\(count)" : "Open a file to go to a line"
        }
        return "Search files by name"
    }

    @ViewBuilder private func rows(_ list: [Match]) -> some View {
        if list.isEmpty {
            Text(query.value.isEmpty ? "No recently opened files" : (found.index == nil ? "Listing files…" : "No matching files"))
                .font(Chrome.label)
                .foregroundStyle(Theme.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.xl)
                .frame(height: Size.QuickOpen.row)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if query.value.isEmpty {
                    Text("recently opened")
                        .font(Chrome.caption)
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, Space.xl)
                        .padding(.top, Space.sm)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { offset, match in
                                Button { open(match) } label: {
                                    QuickOpenRow(path: match.path, positions: match.positions, isSelected: offset == found.selected,
                                                 gitState: workspace.files?.state(of: QuickOpenList.full(match.path, root: root)))
                                }
                                .buttonStyle(.plain)
                                .highlightRow(StoryID.QuickOpen.row(match.path), lit: offset == found.selected) { found.selected = offset }
                                .id(offset)
                                .storyID(StoryID.QuickOpen.row(match.path), press: { open(match) })
                            }
                        }
                        .padding(Space.xs)
                    }
                    .frame(maxHeight: Size.QuickOpen.row * CGFloat(Size.QuickOpen.visibleRows) + Space.md)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: found.selected) { _, value in proxy.scrollTo(value) }
                }
            }
        }
    }

    private func submit(_ list: [Match]) {
        if lineMode {
            let digits = query.value.drop { $0 == ":" }.trimmingCharacters(in: .whitespaces)
            if let line = Int(digits.prefix { $0.isNumber }), let editor = workspace.activeFile?.editor {
                close()
                editor.goTo(line: line)
            }
            return
        }
        guard list.indices.contains(found.selected) else { return }
        open(list[found.selected])
    }

    private func open(_ match: Match) {
        close()
        let path = QuickOpenList.full(match.path, root: root)
        if workspace.box != nil {
            workspace.openBoxFile(path, preview: false)
        } else {
            workspace.openFile(URL(fileURLWithPath: path))
        }
        workspace.activeFile?.editor.focus()
    }

    private func close() { workspace.quickOpen = nil }
}

@MainActor final class QuickOpenList: ObservableObject {
    struct Match: Identifiable, Equatable {
        let path: String
        let positions: [Int]
        var id: String { path }
    }

    @Published private(set) var matches: [Match] = []
    @Published private(set) var index: [String]?
    @Published var selected = 0
    private(set) var ranks = 0
    private var text: String?
    private var recent: [String] = []

    static func full(_ path: String, root: String) -> String { path.hasPrefix("/") ? path : root + "/" + path }

    func search(_ query: String?, recent: [String]) {
        text = query?.trimmingCharacters(in: .whitespaces)
        self.recent = recent
        selected = 0
        rank()
    }

    func listed(_ paths: [String], for typed: String? = nil) {
        if let typed, typed != text { return }
        index = paths
        rank()
    }

    func move(_ step: Int) { selected = min(max(selected + step, 0), max(matches.count - 1, 0)) }

    private func rank() {
        ranks += 1
        guard let text, !text.isEmpty else {
            matches = text == nil ? [] : recent.map { Match(path: $0, positions: []) }
            return
        }
        let needle = Array(text.replacingOccurrences(of: " ", with: "").utf16)
        var scored: [(Int, Match)] = []
        for path in index ?? [] {
            if let result = FuzzyMatch.match(needle, in: path) {
                scored.append((result.score, Match(path: path, positions: result.positions)))
            }
        }
        scored.sort { $0.0 > $1.0 }
        matches = scored.prefix(50).map(\.1)
    }
}

private struct QuickOpenRow: View {
    let path: String
    let positions: [Int]
    let isSelected: Bool
    let gitState: GitStatus.State?

    var body: some View {
        let nameStart = path.utf16.count - (path as NSString).lastPathComponent.utf16.count
        HStack(spacing: Space.md) {
            FileIconView(name: (path as NSString).lastPathComponent, color: gitState.map(Theme.Git.color) ?? Theme.secondary)
            Text(highlighted(from: nameStart, to: path.utf16.count, base: gitState.map(Theme.Git.color) ?? Theme.text, strong: true))
                .font(Chrome.body)
                .lineLimit(1)
            Text(highlighted(from: 0, to: max(0, nameStart - 1), base: Theme.tertiary, strong: false))
                .font(Chrome.label)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md)
        .frame(height: Size.QuickOpen.row)
        .hoverFill(isSelected, Theme.Row.selected(.surface))
        .contentShape(Rectangle())
    }

    private func highlighted(from start: Int, to end: Int, base: Color, strong: Bool) -> AttributedString {
        let marked = Set(positions)
        var result = AttributedString()
        var offset = 0
        for character in path {
            let width = character.utf16.count
            defer { offset += width }
            guard offset >= start, offset < end else { continue }
            var piece = AttributedString(String(character))
            if marked.contains(offset) {
                piece.foregroundColor = strong ? gitState.map(Theme.Git.color) ?? Theme.accent : Theme.accent
                if strong { piece.font = Chrome.bodySemibold }
            } else {
                piece.foregroundColor = base
            }
            result += piece
        }
        return result
    }
}
