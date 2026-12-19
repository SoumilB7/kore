import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
package final class StreamLog {
    let url: URL
    package private(set) var id = ""
    package private(set) var first = 1
    package private(set) var seq = 0
    private var bytes = 0
    private var loaded = false
    private var offsets: [(seq: Int, offset: Int)] = []
    private static let indexEvery = 256
    private var rotateAt = StreamLog.cap
    private var handle: FileHandle?
    private var skippingHistory = false
    private var pending: [Waiting] = []
    private var flushQueued = false
    private var logged: [String: Int] = [:]
    private var held: [String: Waiting] = [:]
    private var heldOrder: [String] = []
    private var heldQueued = false
    private var messageIds: Set<String> = []
    package var flushed: ((_ items: [StreamItem], _ reset: Bool) -> Void)?
    package var senderOf: ((String) -> MessageSender?)?
    // A resumed Claude session's CLI never reports its session id again; the box must keep it.
    package var session: @MainActor () -> String? = { nil }
    package var context: @MainActor () -> ContextUsage? = { nil }
    private var said: String?
    var droppedOnLoad: ((_ dropped: [(text: String, by: String?)]) -> Void)?

    package static let cap = 16 * 1024 * 1024
    package var perSecond: @MainActor () -> Double = { LinkPace.slow.perSecond }
    private var flushedAt: ContinuousClock.Instant?
    static let outputBudget = 1024 * 1024
    static let heldKept = 64 * 1024
    nonisolated static let pieceMax = 256 * 1024

    struct Waiting {
        var event: ChatEvent
        var by: String?
        var text: String?

        init(_ event: ChatEvent, by: String?) {
            self.event = event
            self.by = by
            text = StreamLog.streamed(event)?.text
        }

        var gathered: ChatEvent { text.map { StreamLog.with($0, event) } ?? event }

        mutating func take(_ next: ChatEvent, by: String?) -> Bool {
            guard self.by == by, let piece = StreamLog.streamed(next), let mine = StreamLog.streamed(event), mine.key == piece.key,
                (text?.utf8.count ?? 0) < StreamLog.pieceMax
            else { return false }
            text!.append(piece.text)
            return true
        }
    }

    nonisolated static func streamed(_ event: ChatEvent) -> (key: String, id: String, text: String)? {
        switch event {
        case .text(let id, let kind, let text, let agent): ("t|\(id)|\(kind)|\(agent)", id, text)
        case .toolOutput(let id, let text, let agent): ("o|\(id)|\(agent)", id, text)
        case .commandOutput(let id, let text): ("c|\(id)", id, text)
        default: nil
        }
    }

    nonisolated static func with(_ text: String, _ event: ChatEvent) -> ChatEvent {
        switch event {
        case .text(let id, let kind, _, let agent): .text(id, kind, text, agent: agent)
        case .toolOutput(let id, _, let agent): .toolOutput(id: id, text, agent: agent)
        case .commandOutput(let id, _): .commandOutput(id: id, text)
        default: event
        }
    }

    init(url: URL) { self.url = url }

    private struct Header: Codable { var log: String }
    private struct Peek: Decodable {
        var s: Int?
        var log: String?
        var open: String?
        var close: Bool?
        var by: String?
        var e: Kind?
        struct Kind: Decodable {
            var type: String?
            var id: String?
            var command: String?
            var text: String?

            private enum Keys: String, CodingKey { case type, id, command, text }
            private struct Ref: Decodable { var id: String? }

            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                type = try? c.decodeIfPresent(String.self, forKey: .type)
                id = try? c.decodeIfPresent(String.self, forKey: .id)
                command = type == "commandStarted" ? (try? c.decodeIfPresent(Ref.self, forKey: .command))?.id : nil
                text = type == "messageQueued" ? try? c.decodeIfPresent(String.self, forKey: .text) : nil
            }
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        HostPaths.endOnNewline(url)
        guard let data = try? Data(contentsOf: url) else { return restart(with: [], announce: false) }
        bytes = data.count
        var firstSeq: Int?
        var inHistory = false
        var turnOpen = false
        var commands: [String] = []
        var queued: [(id: String, text: String, by: String?)] = []
        var cliSaid = false
        let decoder = JSONDecoder()
        var offset = 0
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            defer { offset += line.count + 1 }
            guard !line.isEmpty, let peek = try? decoder.decode(Peek.self, from: line) else { continue }
            if let log = peek.log { id = log }
            if let s = peek.s {
                if firstSeq == nil { firstSeq = s }
                seq = s
                if s % Self.indexEvery == 0 { offsets.append((s, offset)) }
            }
            if let e = peek.e, e.type == "userMessage" || e.type == "messageQueued", let message = e.id { messageIds.insert(message) }
            if let e = peek.e, e.type == "sessionIdentified", let session = e.id { said = session }
            if peek.open != nil { inHistory = true }
            if peek.close == true { inHistory = false }
            if !inHistory, let type = peek.e?.type {
                if type == "turnStarted" { turnOpen = true }
                if type == "turnFinished" { turnOpen = false }
                if type == "commandStarted", let command = peek.e?.command, !commands.contains(command) { commands.append(command) }
                if type == "commandEnded", let command = peek.e?.id { commands.removeAll { $0 == command } }
                if type == "messageQueued", let message = peek.e?.id { queued.append((message, peek.e?.text ?? "", peek.by)) }
                if type == "queuedMessage" || type == "userMessage", let message = peek.e?.id { queued.removeAll { $0.id == message } }
                cliSaid = type != "exited"
            } else if peek.open != nil || peek.e != nil {
                cliSaid = true
            }
        }
        if id.isEmpty { return restart(with: [], announce: false) }
        first = firstSeq ?? seq + 1
        if turnOpen { write(StreamItem.items(.turnFinished(nil, .interrupted, duration: nil), seq: &seq)) }
        let at = Date()
        for command in commands { write(StreamItem.items(.commandEnded(id: command, .ended, at: at), seq: &seq)) }
        for message in queued.reversed() { write(StreamItem.items(.queuedMessage(id: message.id, .dropped), seq: &seq)) }
        if cliSaid { write(StreamItem.items(.exited(status: 0), seq: &seq)) }
        if !queued.isEmpty { droppedOnLoad?(queued.map { ($0.text, $0.by) }) }
    }

    package var isEmpty: Bool {
        load()
        return seq < first
    }

    package func holds(message id: String) -> Bool {
        load()
        flush()
        return messageIds.contains(id)
    }

    private func tagged(_ items: [StreamItem]) -> [StreamItem] {
        guard let senderOf else { return items }
        return items.map { item in
            guard case .userMessage(_, _, let id?)? = item.e, let sender = senderOf(id) else { return item }
            var item = item
            item.from = sender
            return item
        }
    }

    private func noteMessages(_ items: [StreamItem]) {
        for item in items {
            switch item.e {
            case .userMessage(_, _, let id?)?, .messageQueued(let id, _, _)?: messageIds.insert(id)
            default: break
            }
        }
    }

    func raw(_ event: ChatEvent) {
        load()
        switch event {
        case .replayed:
            if isEmpty { break }
            if bytes > Self.cap {
                restart(with: [event])
                return
            }
            skippingHistory = true
            return
        case .historyReplaced where skippingHistory:
            return
        case .conversationReset:
            return
        case .earlierHistory:
            skippingHistory = false
        default:
            break
        }
        add(event, by: nil)
    }

    package func add(_ event: ChatEvent, by: String?) {
        load()
        if let output = Self.output(event) {
            if logged[output.id, default: 0] >= Self.outputBudget { return hold(event, id: output.id, by: by) }
            logged[output.id, default: 0] += output.text.utf8.count
        } else if !held.isEmpty {
            releaseHeld()
        }
        if pending.isEmpty || !pending[pending.count - 1].take(event, by: by) {
            pending.append(Waiting(event, by: by))
        }
        if Self.streams(event) {
            guard !flushQueued else { return }
            let gap = Duration.seconds(1 / perSecond())
            let now = ContinuousClock.now
            guard let at = flushedAt, now - at < gap else {
                flushedAt = now
                return flush()
            }
            flushQueued = true
            let left = (at + gap - now).components
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(left.seconds) + Double(left.attoseconds) / 1e18) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.flushQueued else { return }
                    self.flushedAt = .now
                    self.flush()
                }
            }
        } else {
            flush()
        }
    }

    static func output(_ event: ChatEvent) -> (id: String, text: String)? {
        switch event {
        case .toolOutput(let id, let text, _): (id, text)
        case .commandOutput(let id, let text): (id, text)
        default: nil
        }
    }

    private func hold(_ event: ChatEvent, id: String, by: String?) {
        if held[id] == nil {
            var first = Waiting(event, by: by)
            first.text = Self.cutMark + (first.text ?? "")
            held[id] = first
            heldOrder.append(id)
        } else if let piece = Self.output(event)?.text {
            held[id]!.text!.append(piece)
        }
        if held[id]!.text!.utf8.count > Self.heldKept * 2 {
            held[id]!.text = Self.cutMark + OutputTail.tail(held[id]!.text!, bytes: Self.heldKept)
        }
        guard !heldQueued else { return }
        heldQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.heldQueued = false
                self.releaseHeld()
                self.flush()
            }
        }
    }

    static let cutMark = "\n… (output cut)\n"

    private func releaseHeld() {
        for id in heldOrder {
            guard var waiting = held.removeValue(forKey: id) else { continue }
            if let text = waiting.text, text.utf8.count > Self.heldKept + Self.cutMark.utf8.count {
                waiting.text = Self.cutMark + OutputTail.tail(text, bytes: Self.heldKept)
            }
            pending.append(waiting)
        }
        held = [:]
        heldOrder = []
    }

    static func streams(_ event: ChatEvent) -> Bool {
        switch event {
        case .text, .toolOutput, .commandOutput: true
        default: false
        }
    }

    func flush() {
        flushQueued = false
        guard !pending.isEmpty else { return }
        let waiting = pending
        pending = []
        var items: [StreamItem] = []
        for one in waiting { items += StreamItem.items(one.gathered, seq: &seq, by: one.by) }
        items = tagged(items)
        items += identified(items)
        write(items)
        flushed?(items, false)
        if bytes > rotateAt, case .turnFinished? = waiting.last?.event { rotate() }
    }

    package func identify() {
        load()
        flush()
        guard !isEmpty else { return }
        let items = identified([])
        guard !items.isEmpty else { return }
        write(items)
        flushed?(items, false)
    }

    private func identified(_ items: [StreamItem]) -> [StreamItem] {
        var says = false
        for item in items { if case .sessionIdentified(let id)? = item.e { (said, says) = (id, true) } }
        guard !says, let session = session(), session != said else { return [] }
        said = session
        return StreamItem.items(.sessionIdentified(session), seq: &seq)
    }

    private func rotate() {
        var assembler = StreamAssembler()
        let events = assembler.take(read())
        let start = events.lastIndex { if case .replayed = $0 { true } else if case .historyReplaced = $0 { true } else { false } }
        var history: [Waiting] = []
        var earlier: ChatEvent?
        for (i, event) in events.enumerated() where start.map({ i >= $0 }) ?? true {
            switch event {
            case .replayed(let inner), .historyReplaced(let inner): history = inner.map { Waiting($0, by: nil) }
            case .earlierHistory: earlier = event
            default:
                if history.isEmpty || !history[history.count - 1].take(event, by: nil) { history.append(Waiting(event, by: nil)) }
            }
        }
        restart(with: [.replayed(history.map(\.gathered))] + (earlier.map { [$0] } ?? []))
        rotateAt = max(Self.cap, bytes * 2)
    }

    package func restart(with events: [ChatEvent], announce: Bool = true) {
        loaded = true
        pending = []
        logged = [:]
        held = [:]
        heldOrder = []
        skippingHistory = false
        try? handle?.close()
        handle = nil
        id = UUID().uuidString.lowercased()
        first = seq + 1
        said = nil
        var items: [StreamItem] = []
        for event in events { items += StreamItem.items(event, seq: &seq) }
        if !events.isEmpty {
            if let usage = context(), usage.window != nil { items += StreamItem.items(.contextUsage(usage), seq: &seq) }
            items += identified(items)
        }
        items = tagged(items)
        noteMessages(items)
        var data = StreamWire.encode(Header(log: id)) + Data([0x0A])
        for item in items { data += StreamWire.encode(item) + Data([0x0A]) }
        try? HostPaths.privateFile(data, to: url)
        bytes = 0
        offsets = []
        index(items, header: data.count - items.reduce(0) { $0 + StreamWire.encode($1).count + 1 })
        bytes = data.count
        if announce { flushed?(items, true) }
    }

    private func index(_ items: [StreamItem], header start: Int) {
        var at = start
        for item in items {
            let length = StreamWire.encode(item).count + 1
            if item.s % Self.indexEvery == 0 { offsets.append((item.s, at)) }
            at += length
        }
    }

    private func write(_ items: [StreamItem]) {
        noteMessages(items)
        var data = Data()
        var lines: [Int] = []
        for item in items {
            let line = StreamWire.encode(item)
            lines.append(line.count + 1)
            data += line + Data([0x0A])
        }
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) { try? HostPaths.privateFile(StreamWire.encode(Header(log: id)) + Data([0x0A]), to: url) }
            HostPaths.endOnNewline(url)
            handle = try? FileHandle(forWritingTo: url)
            bytes = Int((try? handle?.seekToEnd()) ?? UInt64(bytes))
        }
        var at = bytes
        for (item, length) in zip(items, lines) {
            if item.s % Self.indexEvery == 0 { offsets.append((item.s, at)) }
            at += length
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            HostJournal.writeFailed(url, HostJournal.code(error))
        }
        bytes += data.count
    }

    package func since(_ after: Int?, log: String?) async -> (items: [StreamItem], reset: Bool) {
        load()
        flush()
        let (url, first) = (url, first)
        if let after, log == id, after >= first - 1, after <= seq {
            if after == seq { return ([], false) }
            let offset = offsets.last { $0.seq <= after + 1 }?.offset ?? 0
            let items = await Task.detached(priority: .utility) { Self.read(url, from: offset, first: first).filter { $0.s > after } }.value
            return (items, false)
        }
        let items = await Task.detached(priority: .utility) { Self.read(url, from: 0, first: first) }.value
        return (items, true)
    }

    func read() -> [StreamItem] { Self.read(url, from: 0, first: first) }

    private nonisolated static func read(_ url: URL, from offset: Int, first: Int) -> [StreamItem] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        guard let data = try? handle.readToEnd() else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { line in
            guard let item = try? decoder.decode(StreamItem.self, from: line), item.s >= first else { return nil }
            return item
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

extension HostDaemon {
    func follow(_ client: LinkClient, _ request: ChatFollow) {
        guard let hc = chat(request.chatId) else {
            let missing = missing(request.chatId)
            return client.send(.result(.init(id: "chat.follow:" + request.chatId, ok: false, code: missing.code, message: missing.message)))
        }
        let fresh = hc.stream.isEmpty && hc.ownedHere
        followersChanged(hc)
        hc.stream.identify()
        client.catchUpStarts(hc.id, log: hc.stream.id)
        if !client.caps.contains(LinkMessage.Client.boxRuns) { hc.chat?.automatic = false }
        Task { [weak self, weak client] in
            let (items, reset) = await hc.stream.since(request.after, log: request.log)
            client?.catchUpRead(hc, items, reset: reset)
            guard fresh, let self, let chat = self.live(hc) else { return }
            await chat.startOnce()
        }
    }

    func txFollowersChanged(_ chatId: String) {
        guard let hc = chat(chatId) else { return }
        hc.txFollowed = provenClients.contains { $0.follows(chatId) }
    }

    func unfollowed(_ chatId: String) {
        guard let hc = chat(chatId) else { return }
        followersChanged(hc)
        hc.chat?.automatic = !drivenByFull(hc)
    }

    func drivenByFull(_ hc: HostChat) -> Bool {
        fullClients.contains { $0.streams(hc.id) && !$0.caps.contains(LinkMessage.Client.boxRuns) }
    }

    func streamed(_ hc: HostChat, _ items: [StreamItem], reset: Bool) {
        for client in fullClients where client.streams(hc.id) { client.events(hc, items, reset: reset) }
    }

    func streamRow(_ hc: HostChat, _ event: ChatEvent) {
        switch event {
        case .userMessage(_, _, let id?), .messageQueued(let id, _, _):
            let by = hc.sentBy.removeValue(forKey: id)
            hc.noteRow(id, by: by)
            hc.stream.add(event, by: by)
        default:
            break
        }
    }

    func call(_ data: Data, from client: LinkClient) {
        guard let call = try? JSONDecoder().decode(ChatCall.self, from: data) else {
            return client.sendRaw(StreamWire.encode(ChatCallResult(id: Self.callID(data), ok: false, code: .invalid, message: "A malformed call.")))
        }
        func answer(_ result: ChatCallResult) { client.sendRaw(StreamWire.encode(result)) }
        guard let hc = chat(call.chatId) else {
            let missing = missing(call.chatId)
            return answer(ChatCallResult(id: call.id, ok: false, code: missing.code, message: missing.message))
        }
        if let refusal = Self.held(hc) { return answer(ChatCallResult(id: call.id, ok: false, code: refusal.code, message: refusal.message)) }
        let key = "\(client.callKey ?? "")|\(call.id)"
        if let done = hc.answered.first(where: { $0.id == key }) { return client.sendRaw(done.data) }
        if hc.ran(key) { return answer(ChatCallResult(id: call.id, ok: false, code: .goneAnswer, message: "That was done already.")) }
        if hc.calling[key] != nil {
            hc.calling[key]?.append(client)
            return
        }
        let full = client.control == .full
        if case .deny(let code, let message) = LinkPolicy.check(
            call.command, HostMeta.facts(hc, raise: full), control: full ? .full : .standard, fullAccess: client.mayFullAccess)
        {
            return answer(ChatCallResult(id: call.id, ok: false, code: code, message: message))
        }
        if case .setMode(let mode) = call.command, let line = Self.rootRefusal(hc.provider.id, mode) {
            return answer(ChatCallResult(id: call.id, ok: false, code: .raiseMode, message: line))
        }
        if case .send(_, _, _, let message?) = call.command, hc.stream.holds(message: message) {
            var value = CallValue()
            value.bool = hc.chat?.isBusy ?? false
            let bytes = StreamWire.encode(ChatCallResult(id: call.id, ok: true, value: value))
            hc.keep(key, bytes)
            return client.sendRaw(bytes)
        }
        hc.calling[key] = [client]
        let by = client.rowMark
        let note: String? = nil
        func finish(_ done: ChatCallResult) {
            var result = done
            result.id = call.id
            let bytes = StreamWire.encode(Self.fitted(result))
            hc.keep(key, bytes)
            for waiting in hc.calling.removeValue(forKey: key) ?? [] { waiting.sendRaw(bytes) }
            armIdle(hc)
            broadcast(chats: [hc])
        }
        if case .setArsenal(let tier, let until, let rev) = call.command {
            let refused = tierSaid(tier, until: until, rev: rev, hc)
            return finish(ChatCallResult(id: "", ok: refused == nil, code: refused?.code, message: refused?.line))
        }
        Task { finish(await perform(call.command, hc, by: by, note: note, boxOpeners: client.caps.contains(LinkMessage.Client.boxOpeners))) }
    }

    static let answerBudget = 900 * 1024

    static func fitted(_ result: ChatCallResult) -> ChatCallResult {
        guard StreamWire.encode(result).count > answerBudget, var value = result.value else { return result }
        var fitted = result
        if let text = value.text, text.utf8.count > answerBudget / 2 {
            let tail = Array(text.utf8.suffix(answerBudget / 2))
            value.text = "… (the start is cut: too long to send)\n" + String(decoding: tail, as: UTF8.self)
        }
        if var events = value.events {
            while events.count > 1, StreamWire.encode(events).count > answerBudget * 9 / 10 {
                events.removeFirst(max(1, events.count / 4))
                value.more = true
            }
            value.events = events
        }
        fitted.value = value
        guard StreamWire.encode(fitted).count > answerBudget else { return fitted }
        return ChatCallResult(id: result.id, ok: false, code: .tooLarge, message: "Too large to send")
    }

    private static func callID(_ data: Data) -> String {
        struct Peek: Decodable { var id: String? }
        return (try? JSONDecoder().decode(Peek.self, from: data))?.id ?? ""
    }

    private func perform(_ command: ChatCommand, _ hc: HostChat, by grant: String?, note: String? = nil, boxOpeners: Bool = true) async -> ChatCallResult {
        func fail(_ message: String, _ code: ResultCode? = nil) -> ChatCallResult { ChatCallResult(id: "", ok: false, code: code, message: message) }
        func ok(_ value: CallValue? = nil) -> ChatCallResult { ChatCallResult(id: "", ok: true, value: value) }
        if case .close = command {
            close(hc)
            return ok()
        }
        if case .keepRow(let text, let id) = command {
            hc.sentBy[id] = grant
            if let chat = hc.chat {
                chat.showSent(text, id: id)
            } else {
                hc.stream.add(.userMessage(text: text, attachments: [], id: id), by: grant)
            }
            return ok()
        }
        switch command {
        case .rename(let title) where hc.chat == nil:
            hc.setTitle(title.trimmingCharacters(in: .whitespacesAndNewlines))
            return ok()
        case .send(let text, let files, _, _) where files.isEmpty && !(SlashCommand.renameArgument(text) ?? "").isEmpty:
            hc.rename(SlashCommand.renameArgument(text) ?? "")
            var value = CallValue()
            value.bool = false
            return ok(value)
        case .setAutoCompact(let point):
            hc.setAutoCompact(point)
            return ok()
        case .setDraft(let text):
            var value = CallValue()
            value.bool = hc.setDraft(text)
            return ok(value)
        case .setDraftFiles(let files):
            switch setDraftFiles(files, hc) {
            case .failure(let failure): return fail(failure.message, failure.code)
            case .success(let changed):
                var value = CallValue()
                value.bool = changed
                return ok(value)
            }
        case .draft:
            var value = CallValue()
            value.text = hc.record.draft ?? ""
            return ok(value)
        case .setArsenal(let tier, let until, let rev):
            if let refused = tierSaid(tier, until: until, rev: rev, hc) { return fail(refused.line, refused.code) }
            return ok()
        case .setPlanAllow(let on):
            hc.setPlanAllow(on)
            return ok()
        case .revokeAgentRule(let rule):
            hc.revokeAgentRule(rule)
            return ok()
        case .setOpener(let opener, let saw):
            guard boxOpeners else {
                HostJournal.note("opener ignored", ["chat": hc.id, "by": grant, "reason": "no box-openers"])
                return ok()
            }
            guard hc.setOpener(opener, saw: saw) else { return fail("The owner took that chat over since.", .conflict) }
            return ok()
        default: break
        }
        switch command {
        case .setModel(let model) where !offers(model: model, hc.record.provider):
            return fail("The chat's CLI doesn't offer that model.", .invalid)
        case .setEffort(let level) where !offers(effort: level, hc.record.provider):
            return fail("The chat's CLI doesn't offer that effort.", .invalid)
        default: break
        }
        guard let chat = live(hc) else { return fail("Too many CLIs are running on this box.", .busy) }
        chat.automatic = !drivenByFull(hc)
        let backend = chat.connect()
        do {
            switch command {
            case .send(let text, let files, let queued, let id):
                var urls: [URL] = []
                for file in files {
                    if let path = file.path {
                        guard let place = ServedPath.inside(path, served: config.folders) else {
                            return fail("\(file.name) isn't in a folder this box serves.", .deniedPath)
                        }
                        urls.append(URL(fileURLWithPath: place))
                        continue
                    }
                    guard let url = blobs[file.blob] ?? draftUpload(file.blob, hc) else { return fail("That file isn't on the box any more.", .goneBlob) }
                    urls.append(url)
                }
                if files.isEmpty, let id, Self.continuing(hc, id: id, text: text) {
                    let taken = hc.id + "/" + id
                    guard !sendsTaken.has(taken) else { return ok() }
                    guard chat.sendContinuing(text) else { return fail("The chat can't take a message right now.", .busy) }
                    sendsTaken.add(taken)
                    return ok()
                }
                if let id { hc.sentBy[id] = grant }
                if let note { backend.noteNextTurn(note) }
                let sent = await withCheckedContinuation { done in
                    chat.sendForwarded(text, files: urls, queued: queued, id: id) { done.resume(returning: $0) }
                }
                var value = CallValue()
                value.bool = try sent.get()
                return ok(value)
            case .interrupt:
                if chat.isBusy { chat.stop() } else { await backend.interrupt() }
            case .respond(let approval, let decision):
                if let pending = chat.approvals.pending.first(where: { $0.id == approval }) {
                    chat.answer(pending, decision)
                } else {
                    await backend.respond(to: approval, decision)
                }
                hc.stream.add(.approvalWithdrawn(approval), by: grant)
            case .setMode(let mode):
                let ceiling = chat.raiseCeiling(to: mode)
                do {
                    try await backend.setMode(mode)
                } catch {
                    chat.setModeCeiling(ceiling)
                    throw error
                }
                chat.controls.mode = mode
                hc.stamp()
                hc.noted(chat)
            case .setPlanMode(let on):
                chat.controls.planMode = on
                hc.setPlanMode(on)
                await backend.setPlanMode(on)
                hc.noted(chat)
            case .setModel(let model):
                try await backend.setModel(model)
                chat.controls.modelId = model
                chat.launchModel = model
                hc.setModel(model)
            case .setEffort(let level):
                chat.controls.effort = level
                chat.launchEffort = level
                await backend.setEffort(level)
                hc.setEffort(level)
            case .setFastMode(let on):
                try await backend.setFastMode(on)
                hc.setFast(on)
            case .rename(let title):
                let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                hc.setTitle(title)
                try await backend.rename(title)
                chat.adoptName(title)
                hc.noted(chat)
            case .stopAgent(let id):
                await backend.stopAgent(id)
            case .stopCommand(let id):
                try await backend.stopCommand(id)
            case .backgroundCommand(let id):
                try await backend.backgroundCommand(id)
            case .commandOutput(let id):
                var value = CallValue()
                value.text = await backend.commandOutput(id)
                return ok(value)
            case .watchCommands(let closely):
                await backend.watchCommands(closely)
            case .agentHistory(let id):
                try? await backend.start()
                var value = CallValue()
                value.events = await backend.agentHistory(id)
                return ok(value)
            case .fork(let message, let text):
                try await backend.start()
                return ok(Self.value(try await backend.fork(message: message, text: text)))
            case .forkAtEnd:
                try await backend.start()
                return ok(Self.value(try await backend.forkAtEnd()))
            case .rollback(let message, let text):
                let left = try await chat.rollBackForwarded(message: message, text: text)
                var value = CallValue()
                value.events = left.events
                value.more = left.more
                return ok(value)
            case .restoreFiles(let apply):
                var value = CallValue()
                value.restore = apply ? await backend.restoreFiles() : await backend.restorePlan()
                return ok(value)
            case .earlier(let turns):
                try? await backend.start()
                let page = if let turns { await backend.earlier(turns: turns) } else { await backend.earlier() }
                var value = CallValue()
                value.events = page?.events
                value.more = page?.more
                return ok(value)
            case .history(let before, let turns):
                let page = await backend.history(before: before, turns: min(max(turns, 1), 50))
                var value = CallValue()
                value.events = page?.events
                value.unloadEarlier = page?.earlier
                return ok(value)
            case .earlierMessages:
                var value = CallValue()
                value.messages = await backend.earlierMessages()
                return ok(value)
            case .unloadPoint(let message, let text):
                let point = await backend.unloadPoint(message: message, text: text)
                var value = CallValue()
                value.unloadEarlier = point?.earlier
                value.messages = point?.messages
                return ok(value)
            case .unloaded(let earlier):
                backend.unloaded(to: earlier)
            case .compact(let instructions):
                try await backend.start()
                try await backend.compact(instructions: instructions)
            case .usage:
                var value = CallValue()
                value.reading = try await backend.usage()
                return ok(value)
            case .useReset(let credit, let attempt):
                var value = CallValue()
                value.outcome = try await backend.useReset(credit: credit, attempt: attempt)
                return ok(value)
            case .setRemoteControl:
                return fail("Remote control of a box's chat is turned on on the box.", .command)
            case .relaunch(let reason):
                await backend.relaunch(reason: reason)
            case .close, .keepRow, .setAutoCompact, .setDraft, .setDraftFiles, .draft, .setArsenal, .setPlanAllow, .setOpener, .revokeAgentRule:
                break
            case .listModels:
                var value = CallValue()
                value.models = await backend.listModels()
                return ok(value)
            case .unknown(let tag):
                return fail("Unknown call: \(tag).", .invalid)
            }
            return ok()
        } catch {
            return fail(Chat.reason(error))
        }
    }

    private static func value(_ start: ForkStart) -> CallValue {
        var value = CallValue()
        if case .pending(let point) = start {
            value.forkFrom = point.from
            value.forkAt = point.at
        }
        return value
    }

    func keep(_ file: LinkUploads.File) -> String? { keep(file.data, name: file.name) }

    func keep(_ data: Data, name: String) -> String? {
        sweepUploads(adding: data.count)
        let blob = UUID().uuidString.lowercased()
        let folder = paths.state.appendingPathComponent("uploads/\(blob)", isDirectory: true)
        let url = folder.appendingPathComponent(LinkUploads.safeName(name))
        do {
            try HostPaths.privateFolder(folder)
            try HostPaths.privateFile(data, to: url)
        } catch {
            return nil
        }
        blobs[blob] = url
        return blob
    }

    func sweepUploads(adding size: Int = 0) {
        let folder = paths.state.appendingPathComponent("uploads", isDirectory: true)
        let files = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let dirs = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var kept: [(dir: URL, made: Date, size: Int)] = dirs.map { dir in
            let made = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let inside = (try? files.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
            let size = inside.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: Set(keys)))?.fileSize ?? 0) }
            return (dir, made, size)
        }
        kept.sort { $0.made < $1.made }
        var total = kept.reduce(size) { $0 + $1.size }
        for entry in kept where Date().timeIntervalSince(entry.made) > 24 * 3600 || total > Self.uploadsCap {
            try? files.removeItem(at: entry.dir)
            total -= entry.size
            blobs = blobs.filter { $0.value.deletingLastPathComponent() != entry.dir }
        }
    }

    static let uploadsCap = 200 * 1024 * 1024
}
