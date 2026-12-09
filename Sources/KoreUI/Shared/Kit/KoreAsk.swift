import AppKit
import SwiftUI

@MainActor
struct AskChoice {
    enum Role { case plain, cancel, danger, accent }
    let title: String
    var role: Role = .plain

    init(_ title: String, _ role: Role = .plain) {
        self.title = title
        self.role = role
    }
}

@MainActor
struct AskQuestion {
    var title: String
    var detail: String?
    var choices: [AskChoice]
    var preferred: Int
    var field: String?
    var fieldPrompt = ""
    var tick: String?
    var command: String? = nil
    var key: String
    var picks: [String] = []
    var note: String? = nil
    var rows: [AskRow] = []
    var width: CGFloat? = nil
    var shortDetail: String? = nil
    var retitle: (@MainActor (_ choice: Int, _ ticks: [Bool], _ narrow: Bool) -> String?)? = nil
    var needsTick: Set<Int> = []
    var above: CGPoint? = nil
}

struct AskRow: Equatable {
    var title: String
    var detail: String
    var short: String
}

struct AskAnswer: Equatable {
    let choice: Int
    let text: String
    let ticked: Bool
    var note = ""
    var ticks: [Bool] = []
}

@MainActor @Observable
package final class KoreAsk {
    package static let shared = KoreAsk()

    private(set) var question: AskQuestion?
    package var storyQuestion: (title: String, detail: String?)? { question.map { ($0.title, $0.detail) } }
    package var text = ""
    package var note = ""
    package var ticked = false
    package var ticks: [Bool] = []
    private(set) var ring = 0

    @ObservationIgnored private weak var owner: NSWindow?
    @ObservationIgnored private weak var returnResponder: NSResponder?
    @ObservationIgnored private var host: NSView?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private let closed = NSHashTable<NSWindow>.weakObjects()
    @ObservationIgnored var frontWindow: @MainActor () -> NSWindow? = KoreAsk.front
    @ObservationIgnored var windowless: @MainActor (AskQuestion) -> AskAnswer = KoreAsk.alert
    @ObservationIgnored private var answering: CheckedContinuation<AskAnswer, Never>?
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            guard let self, question != nil else { return event }
            return handle(event)
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self?.windowClosed(window) }
        }
    }

    func windowClosed(_ window: NSWindow?) {
        guard let window else { return }
        closed.add(window)
        if window === owner { cancel() }
    }

    private func canAsk(in window: NSWindow) -> Bool {
        window.contentView != nil && (window.isVisible || !closed.contains(window))
    }

    package var isOpen: Bool { question != nil }
    func holds(_ window: NSWindow) -> Bool { question != nil && owner === window }
    package static var storyOpen: String? { shared.question?.key }
    package static var storyTitle: String? { shared.question?.title }
    package static var storyChoices: [String] { shared.question?.choices.map(\.title) ?? [] }
    package static var storyDetail: String? { shared.question?.detail }
    package static var storyPicks: [String] { shared.question?.picks ?? [] }
    package static var storyRows: [String] { shared.question?.rows.map(\.title) ?? [] }
    package static var storyTicks: [Bool] { shared.ticks }
    package static var storyTitledChoices: [String] {
        guard let question = shared.question else { return [] }
        return question.choices.indices.map { shared.title(of: $0, narrow: false) ?? question.choices[$0].title }
    }

    func ask(_ question: AskQuestion, in window: NSWindow? = nil) async -> AskAnswer {
        await ask(in: window) { question } ?? AskAnswer(choice: Self.cancelIndex(question), text: question.field ?? "", ticked: false)
    }

    func ask(in window: NSWindow? = nil, _ make: () -> AskQuestion?) async -> AskAnswer? {
        if let seam = StorylineSeams.confirm {
            return make().map { AskAnswer(choice: seam($0.key) ? $0.preferred : Self.cancelIndex($0), text: $0.field ?? "", ticked: false) }
        }
        while isOpen { await withCheckedContinuation { waiting.append($0) } }
        guard let question = make() else { wakeNext(); return nil }
        guard let window = window.flatMap({ canAsk(in: $0) ? $0 : nil }) ?? frontWindow(), canAsk(in: window), let content = window.contentView else {
            let answer = windowless(question)
            wakeNext()
            return answer
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        OptionsMenu.shared.close()
        self.question = question
        text = question.field ?? ""
        note = ""
        ticked = false
        ticks = Array(repeating: true, count: question.rows.count)
        ring = question.preferred
        owner = window
        returnResponder = window.firstResponder
        let host = NSHostingView(rootView: AskOverlay(ask: self))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        host.setAccessibilityRole(.sheet)
        content.addSubview(host)
        self.host = host
        if question.field == nil { window.makeFirstResponder(host) }
        UILog.event("ask-open", ["key": question.key])
        return await withCheckedContinuation { answering = $0 }
    }

    func answer(_ index: Int) {
        guard let question, let answering, index >= 0, index < question.choices.count + question.picks.count, canPick(index) else { return }
        let result = AskAnswer(choice: index, text: text, ticked: ticked, note: note, ticks: ticks)
        let title = index < question.choices.count ? question.choices[index].title : question.picks[index - question.choices.count]
        UILog.event("ask-answer", ["key": question.key, "choice": title])
        self.answering = nil
        close()
        answering.resume(returning: result)
        wakeNext()
    }

    private func wakeNext() {
        if !waiting.isEmpty { waiting.removeFirst().resume() }
    }

    func cancel() {
        guard let question else { return }
        answer(Self.cancelIndex(question))
    }

    func toggleTick() { ticked.toggle() }

    func toggleRow(_ index: Int) {
        guard ticks.indices.contains(index) else { return }
        ticks[index].toggle()
    }

    func tickAll(_ on: Bool) { ticks = ticks.map { _ in on } }

    func canPick(_ index: Int) -> Bool {
        guard let question, question.needsTick.contains(index) else { return true }
        return ticks.contains(true)
    }

    func title(of index: Int, narrow: Bool) -> String? {
        guard let question, let retitle = question.retitle else { return nil }
        return retitle(index, ticks, narrow)
    }

    package static func storyCancelLeftOpen() -> String? {
        guard let key = shared.question?.key else { return nil }
        shared.cancel()
        return key
    }

    private func close() {
        host?.removeFromSuperview()
        host = nil
        if let owner, let view = returnResponder as? NSView, view.window === owner { owner.makeFirstResponder(view) }
        owner = nil
        returnResponder = nil
        question = nil
    }

    private func moveRing(_ step: Int) {
        guard let count = question?.choices.count, count > 0 else { return }
        ring = (ring + step + count) % count
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let owner, let question else { return event }
        guard event.window === owner else { return event }
        switch event.type {
        case .keyDown:
            switch event.keyCode {
            case 53: cancel(); return nil
            case 36, 76:
                if event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]) { answer(ring) }
                return nil
            case 48: moveRing(event.modifierFlags.contains(.shift) ? -1 : 1); return nil
            case 123 where question.field == nil, 124 where question.field == nil: moveRing(event.keyCode == 123 ? -1 : 1); return nil
            case 49 where question.field == nil: answer(ring); return nil
            default: break
            }
            guard question.field != nil else { return nil }
            let command = event.modifierFlags.contains(.command)
            if command, !["c", "v", "x", "a", "z"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") { return nil }
            return event
        case .scrollWheel:
            return nil
        default:
            return event
        }
    }

    private static func alert(_ question: AskQuestion) -> AskAnswer {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = [question.detail, question.command].compactMap { $0 }.joined(separator: "\n\n")
        let order = [question.preferred] + question.choices.indices.filter { $0 != question.preferred }
        for index in order {
            let button = alert.addButton(withTitle: question.choices[index].title)
            button.hasDestructiveAction = question.choices[index].role == .danger
        }
        let field = question.field.map { text -> NSTextField in
            let field = NSTextField(string: text)
            field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
            alert.accessoryView = field
            return field
        }
        if let tick = question.tick {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = tick
        }
        let picked = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let index = order.indices.contains(picked) ? order[picked] : cancelIndex(question)
        return AskAnswer(choice: index, text: field?.stringValue ?? question.field ?? "", ticked: alert.suppressionButton?.state == .on)
    }

    static func cancelIndex(_ question: AskQuestion) -> Int {
        question.choices.firstIndex { $0.role == .cancel } ?? max(question.choices.count - 1, 0)
    }

    static func front() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first { $0.isVisible && $0.contentView != nil }
    }
}

extension KoreAsk {
    static func confirm(_ title: String, detail: String? = nil, yes: String, danger: Bool = false, cancelFirst: Bool = false,
                        key: String, in window: NSWindow? = nil) async -> Bool {
        let choices = cancelFirst
            ? [AskChoice("Cancel", .cancel), AskChoice(yes, danger ? .danger : .accent)]
            : [AskChoice(yes, danger ? .danger : .accent), AskChoice("Cancel", .cancel)]
        let yesIndex = cancelFirst ? 1 : 0
        let preferred = danger && cancelFirst ? 0 : yesIndex
        let answer = await shared.ask(AskQuestion(title: title, detail: detail, choices: choices, preferred: preferred, key: key), in: window)
        return answer.choice == yesIndex
    }

    static func tell(_ title: String, detail: String? = nil, key: String, in window: NSWindow? = nil) async {
        _ = await shared.ask(AskQuestion(title: title, detail: detail, choices: [AskChoice("OK", .accent)], preferred: 0, key: key), in: window)
    }

    static func name(_ title: String, current: String, prompt: String = "Name", action: String = "Rename",
                     key: String, in window: NSWindow? = nil) async -> String? {
        let answer = await shared.ask(
            AskQuestion(title: title, choices: [AskChoice("Cancel", .cancel), AskChoice(action, .accent)], preferred: 1,
                        field: current, fieldPrompt: prompt, key: key),
            in: window)
        let name = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return answer.choice == 1 && !name.isEmpty ? name : nil
    }

    enum SaveAnswer { case save, discard, cancel }

    static func saveChanges(_ names: () -> [String], key: String, in window: NSWindow? = nil) async -> SaveAnswer {
        let answer = await shared.ask(in: window) {
            let names = names()
            guard !names.isEmpty else { return nil }
            let title = names.count == 1
                ? "Do you want to save the changes you made to \(names[0])?"
                : "Do you want to save the changes you made to \(names.count) files?"
            let choices = [AskChoice("Don't Save", .danger), AskChoice("Cancel", .cancel), AskChoice(names.count == 1 ? "Save" : "Save All", .accent)]
            return AskQuestion(title: title, detail: "Your changes will be lost if you don't save them.", choices: choices, preferred: 2, key: key)
        }
        guard let answer else { return .discard }
        return switch answer.choice {
        case 2: .save
        case 0: .discard
        default: .cancel
        }
    }
}

private struct AskOverlay: View {
    let ask: KoreAsk
    @FocusState private var fieldFocused: Bool
    @FocusState private var noteFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Theme.background.opacity(Size.Ask.scrim)
                    .contentShape(Rectangle())
                    .onTapGesture { ask.cancel() }
                    .accessibilityHidden(true)
                    .storyAction(StoryID.Ask.scrim) { ask.cancel() }
                if let question = ask.question {
                    let wanted = question.width ?? Size.Ask.width
                    let width = min(wanted, max(proxy.size.width - Size.Ask.margin * 2, 0))
                    let narrow = width < wanted - 0.5
                    if let above = question.above {
                        card(question, width: width, narrow: narrow)
                            .padding(.leading, above.x)
                            .padding(.bottom, above.y)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    } else {
                        card(question, width: width, narrow: narrow)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    private func card(_ question: AskQuestion, width: CGFloat, narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(question.title)
                .font(Chrome.bodyMedium)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = (narrow ? question.shortDetail : nil) ?? question.detail, !detail.isEmpty {
                Text(detail)
                    .font(Chrome.label)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let command = question.command {
                Text(command)
                    .font(TextStyle.code)
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.lg)
                    .padding(.vertical, Space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
                    .storyID(StoryID(.ask, "command"))
            }
            if !question.picks.isEmpty {
                picks(question)
            }
            if !question.rows.isEmpty {
                rows(question, narrow: narrow)
            }
            if question.field != nil {
                TextField("", text: Binding(get: { ask.text }, set: { ask.text = $0 }),
                          prompt: Text(question.fieldPrompt).foregroundStyle(Theme.tertiary))
                    .focused($fieldFocused)
                    .fieldWell(focused: fieldFocused)
                    .selectsName(question.field ?? "", focused: fieldFocused)
                    .onAppear { fieldFocused = true }
                    .accessibilityLabel(Text(question.fieldPrompt))
                    .storyID(StoryID.Ask.field)
            }
            if let prompt = question.note {
                TextField("", text: Binding(get: { ask.note }, set: { ask.note = $0 }),
                          prompt: Text(prompt).foregroundStyle(Theme.tertiary))
                    .focused($noteFocused)
                    .fieldWell(focused: noteFocused)
                    .accessibilityLabel(Text(prompt))
                    .storyID(StoryID.Ask.note)
            }
            if let tick = question.tick {
                Button { ask.toggleTick() } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: ask.ticked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(ask.ticked ? Theme.accent : Theme.secondary)
                        Text(tick).foregroundStyle(Theme.text)
                    }
                    .font(Chrome.label)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(ask.ticked ? .isSelected : [])
                .storyID(StoryID.Ask.tick, press: { ask.toggleTick() })
            }
            HStack(spacing: Space.sm) {
                if question.rows.count > 1 { allNone() }
                Spacer(minLength: 0)
                ForEach(Array(question.choices.enumerated()), id: \.offset) { index, choice in
                    Button(ask.title(of: index, narrow: narrow) ?? choice.title) { ask.answer(index) }
                        .smallButton(prominent: choice.role == .accent, danger: choice.role == .danger)
                        .disabled(!ask.canPick(index))
                        .overlay {
                            if ask.ring == index {
                                RoundedRectangle(cornerRadius: Radius.chip)
                                    .strokeBorder(Theme.accentLine, lineWidth: Stroke.emphasis)
                                    .allowsHitTesting(false)
                            }
                        }
                        .storyID(StoryID.Ask.choice(choice.title), press: { ask.answer(index) })
                }
            }
            .padding(.top, Space.xs)
        }
        .padding(Space.lg)
        .frame(width: width, alignment: .leading)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)
        .contentShape(Rectangle())
        .onTapGesture {}
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(question.title))
        .storyID(StoryID.Ask.card)
    }
}

extension AskOverlay {
    fileprivate func picks(_ question: AskQuestion) -> some View {
        let rows = stride(from: 0, to: question.picks.count, by: 3).map { Array(question.picks.indices[$0..<min($0 + 3, question.picks.count)]) }
        return VStack(alignment: .leading, spacing: Space.sm) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: Space.sm) {
                    ForEach(row, id: \.self) { i in
                        let answer = question.choices.count + i
                        Button { ask.answer(answer) } label: {
                            Text(question.picks[i]).frame(maxWidth: .infinity)
                        }
                        .smallButton()
                        .storyID(StoryID.Ask.choice(question.picks[i]), press: { ask.answer(answer) })
                    }
                    ForEach(0..<(3 - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                }
            }
        }
    }
}

extension AskOverlay {
    fileprivate func rows(_ question: AskQuestion, narrow: Bool) -> some View {
        let tickable = question.rows.count > 1
        let height = Size.Ask.row * CGFloat(min(question.rows.count, Size.Ask.rowsShown))
        return ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(Array(question.rows.enumerated()), id: \.offset) { index, row in
                    let on = ask.ticks.indices.contains(index) && ask.ticks[index]
                    HStack(spacing: Space.sm) {
                        if tickable {
                            Image(systemName: on ? "checkmark.square.fill" : "square")
                                .foregroundStyle(on ? Theme.accent : Theme.tertiary)
                                .font(Chrome.label)
                        }
                        Text(row.title)
                            .font(Chrome.label)
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                        Spacer(minLength: Space.sm)
                        Text(narrow ? row.short : row.detail)
                            .font(Chrome.label)
                            .foregroundStyle(Theme.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(height: Size.Ask.row)
                    .contentShape(Rectangle())
                    .onTapGesture { if tickable { ask.toggleRow(index) } }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(tickable && on ? .isSelected : [])
                    .storyID(StoryID.Ask.row(row.title), press: { if tickable { ask.toggleRow(index) } })
                }
            }
        }
        .scrollIndicators(question.rows.count > Size.Ask.rowsShown ? .automatic : .never)
        .frame(height: height)
    }

    fileprivate func allNone() -> some View {
        HStack(spacing: Space.xs) {
            Button("All") { ask.tickAll(true) }
                .buttonStyle(.plain)
                .storyID(StoryID.Ask.all, press: { ask.tickAll(true) })
            Text("·")
            Button("None") { ask.tickAll(false) }
                .buttonStyle(.plain)
                .storyID(StoryID.Ask.none, press: { ask.tickAll(false) })
        }
        .font(Chrome.label)
        .foregroundStyle(Theme.secondary)
        .fixedSize()
    }
}

extension StoryID.Ask {
    package static func row(_ title: String) -> StoryID { StoryID(.ask, "row", key: title) }
    package static let all = StoryID(.ask, "all")
    package static let none = StoryID(.ask, "none")
    package static let scrim = StoryID(.ask, "scrim")
    package static let note = StoryID(.ask, "card").part(.input)
}
