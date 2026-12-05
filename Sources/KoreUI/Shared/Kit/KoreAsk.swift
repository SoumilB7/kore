import AppKit
import SwiftUI

/// One answer a question offers. `cancel` is what Esc and a click beside the card pick; `danger`
/// is drawn red (it ends or loses something); `accent` is the one the question leans to.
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

/// What Kore asks, in its own card over the window instead of a macOS alert: a line, a note
/// under it, an optional field (a new name) and tick ("Apply to all"), and its answers.
@MainActor
struct AskQuestion {
    var title: String
    var detail: String?
    var choices: [AskChoice]
    /// The answer Return picks, ringed until Tab moves it.
    var preferred: Int
    /// A field's first text (a rename): nil for none.
    var field: String?
    var fieldPrompt = ""
    var tick: String?
    /// The exact command it would run, in a mono well under the detail (Install Jupyter).
    var command: String? = nil
    /// Its name in logs and storylines ("trash", "rename-chat").
    var key: String
    /// Answers picked from rows above the field (a reminder's "15 min"…): answer
    /// `choices.count + i`, with the field's and the note's text as they are.
    var picks: [String] = []
    /// A second, optional field under the first, its prompt: nil for none.
    var note: String? = nil
    /// A list under the detail (Resume after a close): each row a line and what it says beside
    /// it, ticked at first. A tick each only with more than one row; about six show, the rest scroll.
    var rows: [AskRow] = []
    /// Its width when not the usual; a narrow window takes `Size.Ask.margin` off each side.
    var width: CGFloat? = nil
    /// The detail's shorter form, for a card narrower than `width`.
    var shortDetail: String? = nil
    /// A choice's title as the ticks stand and whether the card is narrow (nil: as given).
    var retitle: (@MainActor (_ choice: Int, _ ticks: [Bool], _ narrow: Bool) -> String?)? = nil
    /// Choices that can't be picked with nothing ticked.
    var needsTick: Set<Int> = []
    /// The card's bottom-left corner, from the window content's left and bottom edges: it opens
    /// upward from there (the reminder's, over the composer). Nil: centred.
    var above: CGPoint? = nil
}

/// One row of a question's list: its line, and what it says beside it (shorter when narrow).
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
    /// The list's ticks as they stood (`AskQuestion.rows`).
    var ticks: [Bool] = []
}

/// Kore's own question over a window: the page dimmed under one card, centred, with the accent's
/// corner marks as the option popups have. One at a time (a second waits for the first), and
/// any open option popup closes for it. Esc or a click beside the card cancels; Return picks the
/// ringed answer, Tab and the arrows move the ring. While it's up, the window behind takes no
/// keys or clicks, as an alert's would not.
@MainActor @Observable
package final class KoreAsk {
    package static let shared = KoreAsk()

    private(set) var question: AskQuestion?
    /// The question up now, as a storyline reads it.
    package var storyQuestion: (title: String, detail: String?)? { question.map { ($0.title, $0.detail) } }
    package var text = ""
    package var note = ""
    package var ticked = false
    /// The list's ticks (`AskQuestion.rows`), all at first.
    package var ticks: [Bool] = []
    /// The ringed answer.
    private(set) var ring = 0

    @ObservationIgnored private weak var owner: NSWindow?
    @ObservationIgnored private weak var returnResponder: NSResponder?
    @ObservationIgnored private var host: NSView?
    @ObservationIgnored private var monitor: Any?
    /// Windows that closed: a closed one can live on, its content with it (whatever holds it).
    @ObservationIgnored private let closed = NSHashTable<NSWindow>.weakObjects()
    /// Tests: the window to ask in, and what asks with none.
    @ObservationIgnored var frontWindow: @MainActor () -> NSWindow? = KoreAsk.front
    @ObservationIgnored var windowless: @MainActor (AskQuestion) -> AskAnswer = KoreAsk.alert
    @ObservationIgnored private var answering: CheckedContinuation<AskAnswer, Never>?
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Made at launch (`AppDelegate`), before any window: while a card is up its window's keys and
    /// presses are the card's, not the tabs' or the chat's (monitors aren't run in a fixed order,
    /// so those that act on a window's keys also ask `holds`). It also has to have seen a window
    /// close to know not to ask in it.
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

    /// A window a card can be seen in: not a closed one (shown again, it's open again).
    private func canAsk(in window: NSWindow) -> Bool {
        window.contentView != nil && (window.isVisible || !closed.contains(window))
    }

    /// A question is up.
    package var isOpen: Bool { question != nil }
    /// A question is up over `window`: its keys are the card's.
    func holds(_ window: NSWindow) -> Bool { question != nil && owner === window }
    /// Storylines: the key of the question up now.
    package static var storyOpen: String? { shared.question?.key }
    /// Storylines: the question's line, and its answers' words.
    package static var storyTitle: String? { shared.question?.title }
    package static var storyChoices: [String] { shared.question?.choices.map(\.title) ?? [] }
    package static var storyDetail: String? { shared.question?.detail }
    package static var storyPicks: [String] { shared.question?.picks ?? [] }
    /// Storylines: the list's rows and their ticks, and the choices as the ticks title them.
    package static var storyRows: [String] { shared.question?.rows.map(\.title) ?? [] }
    package static var storyTicks: [Bool] { shared.ticks }
    package static var storyTitledChoices: [String] {
        guard let question = shared.question else { return [] }
        return question.choices.indices.map { shared.title(of: $0, narrow: false) ?? question.choices[$0].title }
    }

    /// Asks in `window` (else the front one) and waits for the answer. With no window at all to
    /// ask in (every one closed while work runs), macOS's alert asks instead: never unasked, never
    /// stuck.
    func ask(_ question: AskQuestion, in window: NSWindow? = nil) async -> AskAnswer {
        await ask(in: window) { question } ?? AskAnswer(choice: Self.cancelIndex(question), text: question.field ?? "", ticked: false)
    }

    /// The same, the question made when its turn comes (one before it may have settled it): nil
    /// asks nothing. A window that closed meanwhile isn't asked in: the front one is.
    func ask(in window: NSWindow? = nil, _ make: () -> AskQuestion?) async -> AskAnswer? {
        // A storyline host answering instead (`StorylineSeams.confirm`): yes is the preferred.
        if let seam = StorylineSeams.confirm {
            return make().map { AskAnswer(choice: seam($0.key) ? $0.preferred : Self.cancelIndex($0), text: $0.field ?? "", ticked: false) }
        }
        while isOpen { await withCheckedContinuation { waiting.append($0) } }
        // Whatever ends this without a card wakes the next in line, as an answer does.
        guard let question = make() else { wakeNext(); return nil }
        guard let window = window.flatMap({ canAsk(in: $0) ? $0 : nil }) ?? frontWindow(), canAsk(in: window), let content = window.contentView else {
            let answer = windowless(question)
            wakeNext()
            return answer
        }
        // Put away in the Dock, its card couldn't be seen.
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

    /// Picks answer `index` (past the choices, a pick's).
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

    /// A row's tick.
    func toggleRow(_ index: Int) {
        guard ticks.indices.contains(index) else { return }
        ticks[index].toggle()
    }

    /// All · None.
    func tickAll(_ on: Bool) { ticks = ticks.map { _ in on } }

    /// Whether answer `index` can be picked as the ticks stand.
    func canPick(_ index: Int) -> Bool {
        guard let question, question.needsTick.contains(index) else { return true }
        return ticks.contains(true)
    }

    /// Answer `index`'s title as the ticks stand (nil: as given).
    func title(of index: Int, narrow: Bool) -> String? {
        guard let question, let retitle = question.retitle else { return nil }
        return retitle(index, ticks, narrow)
    }

    /// Storylines: a question one left up, answered with its cancel so the next starts clear; its key.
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

    /// The window behind takes nothing while it's up; keys go to the card (and its field).
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let owner, let question else { return event }
        guard event.window === owner else { return event }
        switch event.type {
        case .keyDown:
            switch event.keyCode {
            case 53: cancel(); return nil
            case 36, 76:
                // Return alone: held with ⌘, ⇧, ⌥ or ⌃ it's another key, and answers nothing.
                if event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]) { answer(ring) }
                return nil
            case 48: moveRing(event.modifierFlags.contains(.shift) ? -1 : 1); return nil
            case 123 where question.field == nil, 124 where question.field == nil: moveRing(event.keyCode == 123 ? -1 : 1); return nil
            case 49 where question.field == nil: answer(ring); return nil
            default: break
            }
            // Typing goes to the field, with its editing keys; nothing reaches the window's menus.
            guard question.field != nil else { return nil }
            let command = event.modifierFlags.contains(.command)
            if command, !["c", "v", "x", "a", "z"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") { return nil }
            return event
        case .scrollWheel:
            return nil
        default:
            // A press on the card is its own; beside it, the window's isn't reached (the dimmed
            // page takes it and cancels).
            return event
        }
    }

    /// The windowless fallback: the same question in macOS's alert.
    private static func alert(_ question: AskQuestion) -> AskAnswer {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = [question.detail, question.command].compactMap { $0 }.joined(separator: "\n\n")
        // The preferred answer first (Return), the rest after it.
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

    /// The window to ask in: the key one, else the main one, else the front visible one.
    static func front() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first { $0.isVisible && $0.contentView != nil }
    }
}

// MARK: - Shorthands

extension KoreAsk {
    /// Yes (`yes`, red when it `danger`s) or Cancel.
    static func confirm(_ title: String, detail: String? = nil, yes: String, danger: Bool = false, cancelFirst: Bool = false,
                        key: String, in window: NSWindow? = nil) async -> Bool {
        let choices = cancelFirst
            ? [AskChoice("Cancel", .cancel), AskChoice(yes, danger ? .danger : .accent)]
            : [AskChoice(yes, danger ? .danger : .accent), AskChoice("Cancel", .cancel)]
        let yesIndex = cancelFirst ? 1 : 0
        // A question that loses work leans to Cancel.
        let preferred = danger && cancelFirst ? 0 : yesIndex
        let answer = await shared.ask(AskQuestion(title: title, detail: detail, choices: choices, preferred: preferred, key: key), in: window)
        return answer.choice == yesIndex
    }

    /// A line to read, and OK.
    static func tell(_ title: String, detail: String? = nil, key: String, in window: NSWindow? = nil) async {
        _ = await shared.ask(AskQuestion(title: title, detail: detail, choices: [AskChoice("OK", .accent)], preferred: 0, key: key), in: window)
    }

    /// A new name in a field: nil when cancelled or left empty.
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

    /// Save (all), Don't Save, or Cancel, before edits are lost.
    /// `names`: the files still unsaved when its turn comes; none, and nothing's asked (discard:
    /// there's nothing to lose).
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

// MARK: - The card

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
                    // In a narrow window the card is the window less a margin each side.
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
    /// A question's quick picks, three to a row, each its answer at once.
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
    /// A question's list: a tick each (with more than one), the line, and what it says beside
    /// it, which shortens first in a narrow card. About six rows show; the rest scroll.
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

    /// All · None, at the foot's left.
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
    /// A list row, by its line.
    package static func row(_ title: String) -> StoryID { StoryID(.ask, "row", key: title) }
    /// The list's All and None.
    package static let all = StoryID(.ask, "all")
    package static let none = StoryID(.ask, "none")
    /// The dimmed page around the card: a click there cancels.
    package static let scrim = StoryID(.ask, "scrim")
    /// A question's second field (a reminder's note).
    package static let note = StoryID(.ask, "card").part(.input)
}
