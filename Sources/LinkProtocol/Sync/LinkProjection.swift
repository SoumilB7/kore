import Foundation
import KoreCore
import src

@MainActor
package protocol LinkReading {
    func chips(_ entry: TranscriptLog.Entry) -> [Attachment]
    func blocks(_ markdown: String) -> [Block]?
}

@MainActor
package enum LinkProjection {
    package static let textCap = 64 * 1024
    package static let inputCap = 2 * 1024
    package static let resultHead = 1024
    package static let resultTail = 3 * 1024

    package static let diffCap = 256 * 1024

    package static func hunks(_ change: FileChange) -> ([LinkMessage.Hunk], Bool) {
        var size = 0
        var out: [LinkMessage.Hunk] = []
        for hunk in change.hunks {
            var lines: [String] = []
            for line in hunk.lines {
                let mark = switch line.kind {
                case .add: "+"
                case .remove: "-"
                case .context: " "
                }
                let text = mark + line.text
                size += text.utf8.count + 1
                if size > diffCap {
                    out.append(.init(oldStart: hunk.oldStart, newStart: hunk.newStart, lines: lines))
                    return (out, true)
                }
                lines.append(text)
            }
            out.append(.init(oldStart: hunk.oldStart, newStart: hunk.newStart, lines: lines))
        }
        return (out, change.isTruncated)
    }

    package static func permissionActions(_ approval: Approval) -> [CardAction] {
        if approval.autoStop, approval.allowNote != nil { return [.init(id: .deny, label: approval.denyLabel, style: .neutral)] }
        let always: [CardAction] =
            approval.canAlwaysAllow && !approval.autoStop
            ? [.init(id: .allowAlways, label: "Always allow", style: .neutral, refused: true, help: approval.alwaysHelp.isEmpty ? nil : approval.alwaysHelp)] : []
        return [.init(id: .allow, label: approval.autoStop ? "Run once" : "Allow", style: .primary, refused: approval.allowNote != nil ? true : nil)]
            + always + [.init(id: .deny, label: approval.denyLabel, style: approval.id.hasPrefix(ClaudeAutoStops.idPrefix) ? .neutral : .destructive)]
    }

    package static func entry(_ e: TranscriptLog.Entry, folder: URL, reading: any LinkReading) -> LinkEntry {
        let chips = reading.chips(e)
        let kind: LinkEntry.Kind =
            switch e.kind {
            case .user: .user
            case .answer: .answer
            case .thinking: .thinking
            case .plan: .plan
            case .tool: .tool
            case .agent: .agent
            case .notice: .notice
            case .peer: .peer
            case .divider: .divider
            case .mode: .mode
            case .summary: .summary
            }
        let text = capped(e.text, textCap)
        let formatted = [.answer, .plan, .summary].contains(kind)
        var tool: LinkEntry.Tool?
        if e.kind == .tool, let name = e.toolName {
            let input = e.input.map { capped($0, inputCap) }
            let result = e.result.map(headAndTail)
            tool = LinkEntry.Tool(
                name: name, summary: e.summary, input: input?.text, inputLen: e.input?.unicodeScalars.count ?? 0,
                path: e.path.map { relative($0, to: folder) }, readOnly: e.readOnly, result: result,
                resultLen: e.resultScalars ?? e.result?.unicodeScalars.count ?? 0)
        }
        let doc = formatted && !e.text.isEmpty ? reading.blocks(text.text) : nil
        return LinkEntry(
            id: e.id.uuidString, kind: kind, turn: e.turn, text: doc != nil || e.text.isEmpty ? nil : text.text,
            doc: doc, textLen: text.length, done: e.done, isError: e.isError,
            stopped: e.stopped, inTurn: e.inTurn, tool: tool,
            changes: e.changes.isEmpty ? nil : e.changes.map { .init(path: relative($0.path, to: folder), added: $0.added, removed: $0.removed) },
            agent: e.agent.map { .init(id: $0.id, name: $0.name, status: $0.statusName) },
            attachments: chips.isEmpty ? nil : chips.enumerated().map { i, a in
                LinkAttachment(ref: attachmentRef(entryId: e.id.uuidString, index: i), name: a.name, kind: attachmentKind(a.kind))
            },
            sender: e.sender.map { sender(e, $0) })
    }

    package static func sender(_ e: TranscriptLog.Entry, _ s: MessageSender) -> LinkSender {
        let shown = MessageSender.shownText(e.text, sender: s)
        var made = sender(s)
        made.shown = shown == e.text ? nil : capped(shown, textCap).text
        return made
    }

    nonisolated(unsafe) package static var deviceName: @Sendable (String) -> String = { $0 }

    static func sender(_ s: MessageSender) -> LinkSender {
        LinkSender(
            kind: s.kind.rawValue, name: s.name, short: s.short, at: (s.at.timeIntervalSince1970 * 1000).rounded(), outcome: s.outcome?.rawValue,
            last: s.last, reports: s.reports?.map(sender), device: s.device, deviceName: s.device.map { deviceName($0) })
    }

    static func attachmentRef(entryId: String, index: Int) -> String { "\(entryId)/\(index)" }

    package static func attachmentKind(_ kind: Attachment.Kind) -> LinkAttachment.Kind {
        switch kind {
        case .image: .image
        case .text: .text
        case .pdf: .pdf
        case .other: .other
        }
    }

    package static func turn(_ t: TranscriptLog.Turn) -> LinkTurn {
        let outcome: LinkTurn.Outcome =
            switch t.outcome {
            case .completed: .completed
            case .interrupted: .interrupted
            case .failed: .failed
            case .authFailed: .authFailed
            case .slept: .slept
            }
        return LinkTurn(
            id: t.id, startedAt: (t.startedAt.timeIntervalSince1970 * 1000).rounded(), duration: t.duration, finished: t.finished,
            outcome: outcome)
    }

    package static func capped(_ text: String, _ cap: Int) -> (text: String, length: Int, cut: Bool) {
        let scalars = text.unicodeScalars
        let length = scalars.count
        guard length > cap else { return (text, length, false) }
        var head = String.UnicodeScalarView()
        head.append(contentsOf: scalars.prefix(cap))
        return (String(head), length, true)
    }

    package static func piece(_ text: String, from offset: Int) -> (text: String, offset: Int, total: Int) {
        let scalars = Array(text.unicodeScalars)
        let start = min(max(offset, 0), scalars.count)
        var piece = String.UnicodeScalarView()
        piece.append(contentsOf: scalars[start..<min(start + textCap, scalars.count)])
        return (String(piece), start, scalars.count)
    }

    package static func headAndTail(_ text: String) -> String {
        guard text.utf8.count > resultHead + resultTail else { return text }
        let scalars = text.unicodeScalars
        guard let headEnd = scalars.index(scalars.startIndex, offsetBy: resultHead, limitedBy: scalars.endIndex),
            let tailStart = scalars.index(scalars.endIndex, offsetBy: -resultTail, limitedBy: scalars.startIndex),
            headEnd < tailStart
        else { return text }
        return String(scalars[..<headEnd]) + "\n…\n" + String(scalars[tailStart...])
    }

    package static func relative(_ path: String, to folder: URL) -> String {
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : homeRelative(path)
    }

    package static func homeRelative(_ path: String) -> String { homeRelative(path, home: FileManager.default.homeDirectoryForCurrentUser.path) }

    package static func homeRelative(_ path: String, home: String) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
