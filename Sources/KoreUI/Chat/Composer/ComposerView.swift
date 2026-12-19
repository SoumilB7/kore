import UniformTypeIdentifiers
import HostClient
import AppKit
import Combine
import src
import SwiftUI

struct ComposerView: View {
    let chat: Chat
    let workspace: Workspace
    var focused: FocusState<Bool>.Binding
    let openImage: (Attachment) -> Void
    @StateObject private var slashSelection = Local(0)
    @StateObject private var mentions = AtSearch()
    @StateObject private var mentionSelection = Local(0)
    @StateObject private var window = Held<NSWindow?>(nil)
    @Environment(\.chatColumn) private var column
    @StateObject private var pasteMonitor = Held<Any?>(nil)
    @StateObject private var pasteChat = Held<Chat?>(nil)
    @StateObject private var dropTargeted = Local(false)
    @StateObject private var menuFrame = Held<CGRect?>(nil)
    @StateObject private var boxFrame = Held<CGRect>(.zero)
    @StateObject private var barFrame = Held<CGRect>(.zero)
    @StateObject private var slashFrame = Held<CGRect>(.zero)
    @StateObject private var clickMonitor = Held<Any?>(nil)
    @StateObject private var caret = Local<ComposerText.Placed?>(nil)
    @StateObject private var editor = ComposerEditor()
    @StateObject private var slashInsert = Held<SlashInsert?>(nil)
    @StateObject private var wholeDraft = Local(false)
    @StateObject private var pastingDraft = Held(false)
    @StateObject private var recalled = Held<Recalled?>(nil)

    struct Recalled {
        let chat: UUID
        let back: Int
        let draft: String
        let command: SlashCommand?
    }

    struct SlashInsert {
        let chat: UUID
        let before: String
        let spaced: Bool
        let replaced: String
    }

    private func place(at offset: Int? = nil) {
        let draft = chat.draft
        let location = offset.map { offset in
            let index = draft.index(draft.startIndex, offsetBy: min(max(offset, 0), draft.count))
            return NSRange(index..<index, in: draft).location
        } ?? draft.utf16.count
        caret.value = ComposerText.Placed(
            chat: chat.id, range: NSRange(location: location, length: 0), text: draft, serial: (caret.value?.serial ?? 0) + 1)
    }

    private var placeholder: String {
        if chat.accountRestartPending { return "Switching accounts…" }
        if let hint = chat.command?.hint, !hint.isEmpty, chat.draft.isEmpty { return hint }
        if let box = (chat.services as? BoxChatServices)?.connection, !box.isOnline { return "Sends when \(NodeNames.name(box.alias)) is back" }
        guard chat.status.isRunning else {
            return NetworkWatch.shared.isOnline ? "" : "Offline · what you send goes when you're back"
        }
        return chat.provider == .codex ? "Add to this turn…" : "Queue another message…"
    }

    private func reminderButton(inBar: Bool) -> ReminderButton {
        ReminderButton(chat: chat, window: { window.value }, composerTop: { boxFrame.value.minY }, inBar: inBar)
    }

    var body: some View {
        box
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { boxFrame.value = $0 }
            .overlay(alignment: .top) {
                let matches = slashMatches
                if !matches.isEmpty {
                    SlashMenu(
                        matches: matches, selected: min(slashSelection.value, matches.count - 1), current: chat.command?.name,
                        select: { slashSelection.value = $0 }, accept: accept)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { menuFrame.value = $0 }
                        .onDisappear { menuFrame.value = nil }
                        .padding(.bottom, Space.lg)
                        .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                } else if mentionShown {
                    let items = mentions.results
                    AtMenu(
                        items: items, selected: min(mentionSelection.value, items.count - 1),
                        select: { mentionSelection.value = $0 }, accept: acceptMention)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { menuFrame.value = $0 }
                        .onDisappear { menuFrame.value = nil }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, Space.lg)
                        .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                } else if chat.usage.isOpen {
                    let box = boxFrame.value
                    UsagePopup(
                        chat: chat, state: chat.usage, wording: chat.provider.usage,
                        room: max(box.minY - Size.titleRow - Space.lg - Space.xxxl, Size.usageMinRoom)
                    )
                    .padding(.bottom, Space.lg)
                    .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                } else if chat.account.isOpen {
                    AccountPopup(
                        chat: chat, state: chat.account,
                        room: max(boxFrame.value.minY - Size.titleRow - Space.lg - Space.xxxl, Size.usageMinRoom))
                        .padding(.bottom, Space.lg)
                        .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                } else if let kind = chat.picker.open {
                    Group {
                        switch kind {
                        case .model: ModelPicker(chat: chat, state: chat.picker)
                        case .mode: ModePicker(chat: chat, state: chat.picker)
                        }
                    }
                    .padding(.bottom, Space.lg)
                    .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                } else if chat.importer.isOpen {
                    ImportPopup(chat: chat, state: chat.importer) {
                        ImportFilePanel.choose(for: chat.provider, in: window.value) { chat.importer.add(file: $0) }
                    }
                    .padding(.bottom, Space.lg)
                    .frame(height: 0, alignment: .bottom)  // lint:allow a zero-height anchor, not a size
                }
            }
        .background(WindowReader { window.value = $0 })
        .animation(Motion.fadeSlow, value: chat.controls.activeMode.id)
        .onAppear {
            pasteChat.value = chat
            pasteMonitor.value = WindowEvents.monitor(.keyDown) { event in
                noteCopyKey(event)
                return pasteAttachments(event)
            }
            clickMonitor.value = WindowEvents.monitor(.leftMouseDown) { event in
                focusOnPress(event)
                return closeMenu(onClick: event)
            }
        }
        .onDisappear {
            for monitor in [pasteMonitor.value, clickMonitor.value].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
            pasteMonitor.value = nil
            clickMonitor.value = nil
            chat.usage.close()
            chat.account.close()
            chat.importer.close()
            chat.picker.close()
        }
        .onChange(of: chat.account.isEditing) { _, editing in
            if !editing { focused.wrappedValue = true }
        }
        .onChange(of: chat.id) {
            pasteChat.value?.usage.close()
            pasteChat.value?.account.close()
            pasteChat.value?.importer.close()
            pasteChat.value?.picker.close()
            pasteChat.value = chat
            place()
            slashSelection.value = 0
            mentionSelection.value = 0
            recalled.value = nil
            mentions.close()
            if chat.slashClosed { chat.slashClosed = false }
            forgetUndo()
        }
    }

    private func forgetUndo() {
        editor.undo?.removeAllActions()
        editor.view?.breakUndoCoalescing()
    }

    private var box: some View {
        VStack(spacing: 0) {
            if dropTargeted.value {
                Text("Drop to attach")
                    .font(TextStyle.labelMedium)
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: Size.dropZone)
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .strokeBorder(
                                Theme.accentLine,
                                style: StrokeStyle(lineWidth: Stroke.hairline, dash: Size.dropDash)))
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.lg)
            }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.md) {
                        ForEach(chat.attachments) { attachment in
                            AttachmentChip(
                                attachment: attachment, selected: wholeDraft.value, focused: focused.wrappedValue,
                                open: { openImage(attachment) }
                            ) {
                                chat.removeAttachment(attachment.id)
                            }
                            .storyID(StoryID.Composer.attachment(attachment.name))
                        }
                    }
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.lg)
                }
            }
            field
            Rectangle().fill(Theme.border).frame(height: Stroke.hairline)
            let outside = Size.Reminder.outside(column)
            ComposerBar(chat: chat, attach: attach, slash: toggleSlash, reminder: outside ? nil : reminderButton(inBar: true)) { slashFrame.value = $0 }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barFrame.value = $0 }
                .overlay(alignment: .leading) {
                    if outside {
                        Color.clear.frame(width: 0, height: 0)
                            .overlay(alignment: .trailing) { reminderButton(inBar: false).fixedSize() }
                            .offset(x: -Size.Reminder.gap, y: (Inset.composerBar.top - Inset.composerBar.bottom) / 2)
                    }
                }
        }
        .modeOutline(chat.controls.activeMode.rung, focused: focused.wrappedValue, highlighted: dropTargeted.value)
        .onDrop(of: Self.dropped(onBox: chat.services.onBox), isTargeted: Binding(get: { dropTargeted.value }, set: { dropTargeted.value = $0 })) { providers in
            let boxFiles = providers.filter { $0.hasItemConformingToTypeIdentifier(BoxFileRef.dragType) }
            for provider in boxFiles {
                _ = provider.loadDataRepresentation(forTypeIdentifier: BoxFileRef.dragType) { data, _ in
                    let paths = data.map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) } ?? []
                    Task { @MainActor in chat.attach(paths.map(BoxFileRef.url)) }
                }
            }
            Attachments.load(providers.filter { !boxFiles.contains($0) }) { chat.attach($0) }
            focused.wrappedValue = true
            return true
        }
    }

    private static func dropped(onBox: Bool) -> [UTType] {
        onBox ? [.fileURL, .image, UTType(importedAs: BoxFileRef.dragType)] : [.fileURL, .image]
    }

    private var field: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            if let command = chat.command {
                CommandChip(
                    command: command, selection: wholeDraft.value ? Theme.Selection.chip(focused: focused.wrappedValue) : nil,
                    open: openSlash)
            }
            textField
        }
        .padding(Inset.field)
        .contentShape(Rectangle())
        .onTapGesture {
            focused.wrappedValue = true
            if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown {
                editor.placeCaret(at: event.locationInWindow)
            }
        }
        .storyMark(StoryID.Composer.fieldBox)
    }

    private var textField: some View {
        let font = TextStyle.bodyFont
        let baseline = ComposerText.baseline(font)
        return ComposerText(
            chat: chat.id, text: chat.draft, font: font, placed: caret.value, editor: editor,
            changed: { chat.draft = $0 }, command: perform,
            draft: ComposerText.WholeDraft(
                hasMore: { !chat.attachments.isEmpty || chat.command != nil },
                selected: selectWhole,
                clipboard: clipboard,
                replaced: { if !pastingDraft.value { setMore(attachments: [], command: nil) } })
        )
        .focused(focused)
        .alignmentGuide(.firstTextBaseline) { _ in baseline }
        .overlay(alignment: .topLeading) {
            if chat.draft.isEmpty, !placeholder.isEmpty {
                Text(placeholder)
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }
        }
        .storyID(StoryID.Composer.field)
        .onChange(of: slashToken) { old, new in
            slashSelection.value = 0
            PointerGate.keyed()
            if new?.range.lowerBound != old?.range.lowerBound, chat.slashClosed { chat.slashClosed = false }
        }
        .onChange(of: slashMatches.isEmpty) { _, empty in if !empty { chat.closePopups(keeping: .slash) } }
        .onChange(of: mentionToken) { old, new in mentionChanged(old, new) }
        .onChange(of: mentionShown) { _, shown in if shown { chat.closePopups(keeping: .slash) } }
    }

    private func perform(_ view: ComposerTextView, _ command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
            #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if let key = view.key, !key.modifierFlags.isDisjoint(with: [.shift, .option]) {
                view.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            let queue = view.key.map(ComposerTextView.isQueueKey) ?? false
            if acceptSlash() == .ignored, acceptMentionKey() == .ignored { PendingRenders.after(chat) { chat.send(queue: queue) } }
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            chat.cycleMode()
            return true
        case #selector(NSResponder.insertTab(_:)):
            if acceptSlash() == .ignored, acceptMentionKey() == .ignored { view.insertText("    ", replacementRange: view.selectedRange()) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            escape(view)
            return true
        case #selector(NSResponder.moveUp(_:)):
            return moveSlash(-1) == .handled || moveMention(-1) == .handled || recall(view, older: true)
        case #selector(NSResponder.moveDown(_:)):
            return moveSlash(1) == .handled || moveMention(1) == .handled || recall(view, older: false)
        case #selector(NSResponder.deleteBackward(_:)) where !view.wholeDraft:
            return removeCommand(view)
        default:
            if view.wholeDraft, view.string.isEmpty, NSStringFromSelector(command).hasPrefix("delete") {
                setMore(attachments: [], command: nil)
                view.endWholeDraft()
                return true
            }
            return false
        }
    }

    private func escape(_ view: NSTextView) {
        let selection = chat.transcript.selection
        switch EscStep.next(
            overlay: workspace.hasOverlay, slashMenu: !slashMatches.isEmpty || mentionShown, popup: chat.hasPopup, selection: selection.hasSelection,
            running: chat.isBusy, sheet: view.window?.attachedSheet != nil || NSApp.modalWindow != nil)
        {
        case .closeOverlay: workspace.closeOverlay()
        case .closeSlashMenu: chat.slashClosed = true
        case .closePopup: chat.closePopups()
        case .clearSelection: selection.clear()
        case .stop: chat.stop()
        case .nothing: break
        }
    }

    private var recalling: Recalled? {
        guard let kept = recalled.value, kept.chat == chat.id, kept.draft == chat.draft, kept.command == chat.command,
            chat.attachments.isEmpty
        else { return nil }
        return kept
    }

    private func recall(_ view: ComposerTextView, older: Bool) -> Bool {
        guard !composing, view.shown == chat.draft, view.selectedRange().length == 0 else { return false }
        let kept = recalling
        if kept == nil {
            recalled.value = nil
            guard older, chat.draft.isEmpty, chat.command == nil, chat.attachments.isEmpty else { return false }
        } else if !(older ? view.caretOnFirstLine : view.caretOnLastLine) {
            return false
        }
        let messages = chat.transcript.sentMessages
        let back = (kept?.back ?? -1) + (older ? 1 : -1)
        guard back < messages.count else { return kept != nil }
        if back < 0 {
            recalled.value = nil
            chat.command = nil
            chat.draft = ""
        } else {
            let (command, draft) = Chat.split(messages[messages.count - 1 - back], commands: chat.controls.commands)
            recalled.value = Recalled(chat: chat.id, back: back, draft: draft, command: command)
            chat.command = command
            chat.draft = draft
        }
        place(at: older ? 0 : nil)
        forgetUndo()
        return true
    }

    private func pasteAttachments(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
            event.charactersIgnoringModifiers == "v",
            let window = window.value, event.window === window,
            let view = editor.view, window.firstResponder === view, let chat = pasteChat.value
        else { return event }
        let board = DraftClipboard.pasteboard
        if pasteDraft(from: board, into: chat) { return nil }
        guard let pasted = Attachments.pasted(board) else { return event }
        Task { @MainActor in
            if let urls = await pasted.urls() { chat.attach(urls) }
        }
        return nil
    }

    private func noteCopyKey(_ event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
            event.charactersIgnoringModifiers?.lowercased() == "c",
            let window = window.value, event.window === window,
            let view = editor.view, let chat = pasteChat.value, workspace.activeTab.chat === chat
        else { return }
        let selected = view.selectedRange().length
        guard selected > 0 else { return }
        let before = DraftClipboard.pasteboard.changeCount
        var target = window.firstResponder
        while let current = target, !current.responds(to: #selector(NSText.copy(_:))) { target = current.nextResponder }
        let responder = ComposerCopyKey.name(window.firstResponder), taker = ComposerCopyKey.name(target)
        let whole = view.wholeDraft
        DispatchQueue.main.async {
            ComposerCopyKey.Note(
                responder: responder, target: taker, selected: selected, whole: whole,
                wrote: DraftClipboard.pasteboard.changeCount != before
            ).log()
        }
    }

    private func selectWhole(_ whole: Bool) {
        wholeDraft.value = whole
        guard whole, let chat = pasteChat.value else { return }
        UILog.event("composer-select-all", Self.counts(chat.attachments, command: chat.command))
    }

    private static func counts(_ attachments: [Attachment], command: SlashCommand?) -> KeyValuePairs<String, String?> {
        [
            "images": String(attachments.filter { $0.kind == .image }.count),
            "files": String(attachments.filter { $0.kind != .image }.count),
            "command": command == nil ? "no" : "yes",
        ]
    }

    private func clipboard(_ view: ComposerTextView, _ action: ComposerTextView.Clipboard) -> Bool {
        guard let chat = pasteChat.value else { return false }
        switch action {
        case .copy, .cut:
            guard view.wholeDraft, view.shown == chat.draft else { return false }
            let board = DraftClipboard.pasteboard
            let before = board.changeCount
            DraftClipboard.copy(
                provider: chat.provider.id, text: chat.draft, command: chat.command, attachments: chat.attachments,
                box: (chat.services as? BoxChatServices)?.connection.alias, to: board)
            UILog.event(action == .cut ? "composer-cut-all" : "composer-copy-all", Self.counts(chat.attachments, command: chat.command))
            if action == .cut, board.changeCount != before, DraftClipboard.isOn(board) {
                if view.string.isEmpty {
                    setMore(attachments: [], command: nil)
                    view.endWholeDraft()
                } else {
                    view.delete(nil)
                }
            }
            return true
        case .paste:
            return pasteDraft(from: DraftClipboard.pasteboard, into: chat)
        }
    }

    private func pasteDraft(from board: NSPasteboard, into chat: Chat) -> Bool {
        guard let pasting = DraftClipboard.pasting(from: board, box: (chat.services as? BoxChatServices)?.connection.alias) else { return false }
        Task { @MainActor in
            guard let (draft, urls) = await pasting.value, pasteChat.value === chat else { return }
            paste(draft, urls: urls, into: chat)
        }
        return true
    }

    private func paste(_ draft: DraftClipboard, urls: [URL], into chat: Chat) {
        let replacingAll = editor.view?.wholeDraft == true
        let before = replacingAll ? [] : chat.attachments
        var command = replacingAll ? nil : chat.command
        var text = draft.text
        if let copied = draft.command, copied.kind == .command {
            let known =
                draft.provider == chat.provider.id
                ? copied.slashCommand
                : chat.controls.offered.first { $0.kind == .command && $0.name == copied.name }
            if command == nil, let known {
                command = known
            } else {
                text = text.isEmpty ? "/\(copied.name)" : "/\(copied.name) \(text)"
            }
        }
        let pasted = urls.map(Attachment.init(url:))
        if let view = editor.view, view.shown == chat.draft, !text.isEmpty || replacingAll {
            let range = view.selectedRange()
            pastingDraft.value = true
            view.breakUndoCoalescing()
            if view.shouldChangeText(in: range, replacementString: text) {
                view.replaceCharacters(in: range, with: text)
                view.didChangeText()
                view.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
                view.scrollRangeToVisible(view.selectedRange())
            }
            pastingDraft.value = false
        } else if !text.isEmpty || replacingAll {
            chat.draft = replacingAll ? text : chat.draft + text
            place()
        }
        editor.view?.endWholeDraft()
        setMore(attachments: before + pasted, command: command)
        editor.view?.breakUndoCoalescing()
        UILog.event("composer-paste-all", Self.counts(pasted, command: draft.command?.slashCommand))
    }

    private func setMore(attachments: [Attachment], command: SlashCommand?) {
        guard let chat = pasteChat.value else { return }
        Self.swap(chat, attachments: attachments, command: command, undo: editor.undo)
    }

    private static func swap(_ chat: Chat, attachments: [Attachment], command: SlashCommand?, undo: UndoManager?) {
        let attachmentsBefore = chat.attachments
        let commandBefore = chat.command
        guard attachmentsBefore.map(\.id) != attachments.map(\.id) || commandBefore != command else { return }
        undo?.registerUndo(withTarget: chat) { [weak undo] chat in
            MainActor.assumeIsolated { swap(chat, attachments: attachmentsBefore, command: commandBefore, undo: undo) }
        }
        chat.setAttachments(attachments)
        chat.command = command
    }

    private func removeCommand(_ view: NSTextView) -> Bool {
        guard chat.command != nil, !view.hasMarkedText(), view.selectedRange() == NSRange(location: 0, length: 0) else { return false }
        chat.command = nil
        return true
    }

    private func attach() {
        AttachPanel.choose(for: chat, over: window.value) { [chat, focused] urls in
            if !urls.isEmpty { chat.attach(urls) }
            focused.wrappedValue = true
        }
    }

    private var selectedRange: Range<String.Index>? {
        let draft = chat.draft
        if let view = editor.view, view.shown == draft { return Range(view.selectedRange(), in: draft) }
        guard let kept = caret.value, kept.chat == chat.id, kept.text == draft else { return nil }
        return Range(kept.range, in: draft)
    }

    private var caretIndex: String.Index? {
        guard let range = selectedRange else { return chat.draft.endIndex }
        return range.isEmpty ? range.lowerBound : nil
    }

    private var slashToken: SlashToken? {
        guard recalling == nil, let caret = caretIndex else { return nil }
        return SlashToken(in: chat.draft, caret: caret, skills: chat.provider == .codex)
    }

    private var slashMatches: [SlashCommand] {
        guard !chat.slashClosed, let token = slashToken else { return [] }
        let remote = SlashCommand.remote(on: chat.controls.remote != nil, unavailable: chat.controls.remoteUnavailable)
        return SlashCommand.matches(chat.controls.offered, sigil: token.sigil, query: token.query, remote: remote, link: LinkTaps.slash?() ?? [])
    }

    private var composing: Bool { editor.view?.hasMarkedText() ?? false }

    private func moveSlash(_ delta: Int) -> KeyPress.Result {
        let count = slashMatches.count
        guard count > 0, !composing else { return .ignored }
        slashSelection.value = min(max(slashSelection.value + delta, 0), count - 1)
        PointerGate.keyed()
        return .handled
    }

    private func acceptSlash() -> KeyPress.Result {
        let matches = slashMatches
        guard !matches.isEmpty, !composing else { return .ignored }
        accept(matches[min(slashSelection.value, matches.count - 1)])
        return .handled
    }

    private func openSlash() {
        chat.slashClosed = false
        focused.wrappedValue = true
        if slashToken != nil { return }
        var draft = chat.draft
        let range = selectedRange ?? draft.endIndex..<draft.endIndex
        let spaced = range.lowerBound > draft.startIndex && !draft[draft.index(before: range.lowerBound)].isWhitespace
        let offset = draft.distance(from: draft.startIndex, to: range.lowerBound) + (spaced ? 2 : 1)
        slashInsert.value = SlashInsert(
            chat: chat.id, before: String(draft[..<range.lowerBound]) + (spaced ? " " : ""), spaced: spaced,
            replaced: String(draft[range]))
        draft.replaceSubrange(range, with: spaced ? " /" : "/")
        chat.draft = draft
        place(at: offset)
    }

    private func toggleSlash() {
        guard !slashMatches.isEmpty, let token = slashToken else { return openSlash() }
        focused.wrappedValue = true
        guard token.sigil == "/", !composing else {
            chat.slashClosed = true
            return
        }
        let draft = chat.draft
        let inserted = slashInsert.value.flatMap { $0.chat == chat.id && draft[..<token.range.lowerBound] == $0.before ? $0 : nil }
        slashInsert.value = nil
        var removed = token.removal(in: draft)
        var replacement = ""
        if let inserted {
            removed = (inserted.spaced ? draft.index(before: token.range.lowerBound) : token.range.lowerBound)..<token.range.upperBound
            replacement = inserted.replaced
        }
        let range = NSRange(removed, in: draft)
        if let view = editor.view, view.shown == draft, view.shouldChangeText(in: range, replacementString: replacement) {
            view.breakUndoCoalescing()
            view.replaceCharacters(in: range, with: replacement)
            view.didChangeText()
            view.breakUndoCoalescing()
            view.setSelectedRange(NSRange(location: range.location, length: (replacement as NSString).length))
        } else {
            var text = draft
            text.replaceSubrange(removed, with: replacement)
            chat.draft = text
            place(at: draft.distance(from: draft.startIndex, to: removed.lowerBound) + replacement.count)
        }
    }

    private func accept(_ command: SlashCommand) {
        let insertion = command.kind == .skill ? command.insertion : ""
        let (draft, caret) = slashToken.map { $0.replacing(in: chat.draft, with: insertion) } ?? (chat.draft, chat.draft.count)
        if command.kind == .command { chat.command = command }
        chat.draft = draft
        place(at: caret)
        chat.slashClosed = false
        focused.wrappedValue = true
        forgetUndo()
        if command.kind == .kore {
            switch command.name {
            case SlashCommand.account.name: chat.openAccount()
            case SlashCommand.remoteName: if !command.unavailable { chat.setRemoteControl(!command.on) }
            case SlashCommand.usage.name: chat.openUsage()
            default: if !command.unavailable { LinkTaps.slashChosen?(command.name) }
            }
        }
    }

    private var mentionToken: SlashToken? {
        guard recalling == nil, let caret = caretIndex,
            let token = SlashToken(in: chat.draft, caret: caret, skills: false, mentions: true),
            token.sigil == "@"
        else { return nil }
        return token
    }

    private var mentionShown: Bool {
        !chat.slashClosed && !mentions.results.isEmpty && slashMatches.isEmpty && mentionToken != nil
    }

    private var mentionCandidates: AtCandidates {
        let controls = chat.controls
        let tabs = workspace.tabs.filter { $0.id != workspace.activeTab.id && !$0.isEmpty }
        return AtCandidates(
            recent: workspace.recentFiles.map(workspace.relativePath), models: controls.models, currentModel: controls.modelId,
            skills: controls.commands.filter { $0.kind == .skill },
            tabs: tabs.map { AtCandidates.Tab(id: $0.id.uuidString, title: $0.title) })
    }

    private func mentionChanged(_ old: SlashToken?, _ new: SlashToken?) {
        mentionSelection.value = 0
        guard let new else { return mentions.close() }
        PointerGate.keyed()
        if new.range.lowerBound != old?.range.lowerBound {
            if chat.slashClosed { chat.slashClosed = false }
            if old == nil { mentions.open(chat.folder) }
        }
        mentions.search(new.query, mentionCandidates, wait: !new.query.isEmpty)
    }

    private func moveMention(_ delta: Int) -> KeyPress.Result {
        let count = mentions.results.count
        guard mentionShown, count > 0, !composing else { return .ignored }
        mentionSelection.value = min(max(mentionSelection.value + delta, 0), count - 1)
        PointerGate.keyed()
        return .handled
    }

    private func acceptMentionKey() -> KeyPress.Result {
        let items = mentions.results
        guard mentionShown, !items.isEmpty, !composing else { return .ignored }
        acceptMention(items[min(mentionSelection.value, items.count - 1)])
        return .handled
    }

    private func acceptMention(_ item: AtItem) {
        let shown = mentions.results
        let insertion = item.kind == .skill ? "$\(item.key) " : ""
        let (draft, caret) = mentionToken.map { $0.replacing(in: chat.draft, with: insertion) } ?? (chat.draft, chat.draft.count)
        chat.draft = draft
        place(at: caret)
        mentions.close()
        chat.slashClosed = false
        focused.wrappedValue = true
        forgetUndo()
        switch item.kind {
        case .file, .folder:
            let url = chat.folder.appendingPathComponent(item.key, isDirectory: item.kind == .folder)
            if !chat.attachments.contains(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) { chat.attach([url]) }
        case .model:
            if item.key != chat.controls.modelId, let option = chat.controls.models.first(where: { $0.id == item.key }) {
                chat.setModel(option)
            }
        case .skill:
            break
        case .tab:
            if let tab = workspace.tabs.first(where: { $0.id.uuidString == item.key }) { workspace.select(tab) }
        }
        UILog.event(
            "composer-mention",
            [
                "cli": chat.provider.id, "kind": item.kind.name, "rows": String(shown.count),
                "kinds": AtItem.Kind.allCases.filter { kind in shown.contains { $0.kind == kind } }.map(\.name).joined(separator: ","),
            ])
    }

    private func focusOnPress(_ event: NSEvent) {
        guard let window = window.value, event.window === window, let content = window.contentView,
            let view = editor.view, view.isSelectable, window.firstResponder !== view,
            let chat = pasteChat.value, workspace.activeTab.chat === chat
        else { return }
        guard let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
            hit === view || (view.enclosingScrollView as? ComposerScrollView).map(hit.isDescendant(of:)) == true
        else { return }
        window.makeFirstResponder(view)
    }

    private func closeMenu(onClick event: NSEvent) -> NSEvent? {
        guard let window = window.value, event.window === window, let content = window.contentView else { return event }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        guard let chat = pasteChat.value else { return event }
        if barFrame.value.contains(point) {
            let chip = chat.picker.chips.first { $0.value.contains(point) }?.key
            chat.closePopups(keeping: slashFrame.value.contains(point) ? .slash : chip?.popup)
        } else if let menu = menuFrame.value, !menu.contains(point), !boxFrame.value.contains(point) {
            chat.slashClosed = true
        }
        return event
    }
}

package enum ComposerCopyKey {
    struct Note {
        let responder: String
        let target: String
        let selected: Int
        let whole: Bool
        let wrote: Bool

        @MainActor func log() {
            let yes = { (b: Bool) in b ? "yes" : "no" }
            UILog.event(
                "composer-copy-key",
                ["responder": responder, "target": target, "selected": String(selected), "whole": yes(whole), "wrote": yes(wrote)])
            if StoryHost.installed {
                ComposerCopyKey.last = "responder=\(responder) target=\(target) selected=\(selected) whole=\(yes(whole)) wrote=\(yes(wrote))"
            }
        }
    }

    @MainActor package static var last: String?

    static func name(_ responder: NSResponder?) -> String {
        guard let responder else { return "none" }
        let full = String(describing: type(of: responder))
        return full.firstIndex(of: "<").map { String(full[..<$0]) } ?? full
    }
}
