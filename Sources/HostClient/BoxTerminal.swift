import Foundation
import LinkProtocol

enum BoxStreams {
    package static let pushed: Set<String> = [PtyOutput.type, PtyExit.type, PtyState.type, GitChanged.type, WindowShown.Select.type]

    package static func key(_ type: String, _ data: Data) -> String? {
        struct Peek: Decodable {
            var ptyId: String?
            var root: String?
            var windowId: String?
        }
        guard let peek = try? JSONDecoder().decode(Peek.self, from: data) else { return nil }
        if type == GitChanged.type { return peek.root.map(git) }
        if type == WindowShown.Select.type { return peek.windowId.map(select) }
        return peek.ptyId.map(pty)
    }

    package static func select(_ windowId: String) -> String { "select:" + windowId }

    package static func pty(_ id: String) -> String { "pty:" + id }
    package static func git(_ root: String) -> String { "git:" + root }
}

@MainActor
package final class BoxPty {
    package let connection: HostConnection
    package let cwd: String
    package private(set) var ptyId: String?
    package private(set) var shell: String?
    package private(set) var exitCode: Int32?
    package private(set) var busy = false
    private(set) var stood: Int64 = 0

    package var output: (@MainActor (Data, _ reset: Bool) -> Void)?
    package var exited: (@MainActor (Int32) -> Void)?
    package var failed: (@MainActor (String) -> Void)?
    package var opened: (@MainActor (String) -> Void)?
    package var unsent: (@MainActor (String?) -> Void)?
    private(set) var unsentLine: String?

    private final class Holder { weak var pty: BoxPty? }
    private static var holders: [String: Holder] = [:]

    private var size: (cols: Int, rows: Int)
    private var sentSize: (cols: Int, rows: Int)?
    private var opening = false
    private var closed = false
    private var early = Data()
    private var waitingKey: String?

    package init(connection: HostConnection, cwd: String, cols: Int = 80, rows: Int = 24) {
        self.connection = connection
        self.cwd = cwd
        size = (cols, rows)
    }

    package init(connection: HostConnection, left: PtyListed.Entry, cols: Int = 80, rows: Int = 24) {
        self.connection = connection
        cwd = left.cwd
        size = (cols, rows)
        ptyId = left.ptyId
        shell = left.shell
        resuming = true
        hold(left.ptyId)
    }

    static func held(_ alias: String, _ ptyId: String) -> Bool { holders[alias + "\u{0}" + ptyId]?.pty != nil }

    private func hold(_ id: String) {
        let key = connection.alias + "\u{0}" + id
        if let other = Self.holders[key]?.pty, other !== self { return }
        let holder = Holder()
        holder.pty = self
        Self.holders[key] = holder
    }

    private func holds(_ id: String) -> Bool { Self.holders[connection.alias + "\u{0}" + id]?.pty === self }

    private func stopListening(_ id: String) {
        guard holds(id) else { return }
        Self.holders[connection.alias + "\u{0}" + id] = nil
        connection.boxReaders[BoxStreams.pty(id)] = nil
        connection.onSnapshot(BoxStreams.pty(id), nil)
    }

    private func say(unsent line: String?) {
        guard line != unsentLine else { return }
        unsentLine = line
        unsent?(line)
    }

    private var resuming = false

    package func open() {
        if resuming, let ptyId, !closed {
            resuming = false
            listen(ptyId)
            opened?(shell ?? "shell")
            if connection.isOnline { reattach() }
            return
        }
        guard ptyId == nil, !opening, !closed else { return }
        let waiting = "pty-open:" + String(UInt(bitPattern: ObjectIdentifier(self).hashValue))
        guard connection.isOnline else {
            waitingKey = waiting
            connection.onSnapshot(waiting) { [weak self] in
                guard let self else { return }
                self.connection.onSnapshot(waiting, nil)
                self.open()
            }
            return
        }
        guard connection.caps.contains("pty") else {
            return failed?(connection.control == .full ? "\(NodeNames.name(connection.alias)) needs an update for terminals" : "Terminals need a grant with full control on \(NodeNames.name(connection.alias))") ?? ()
        }
        opening = true
        Task { await self.opened() }
    }

    private func opened() async {
        let ask = size
        let cwd = cwd
        let (result, raw) = await connection.commandRaw { StreamWire.encode(PtyOpen(id: $0, cwd: cwd, cols: ask.cols, rows: ask.rows)) }
        opening = false
        let answer = raw.flatMap { try? JSONDecoder().decode(PtyResult.self, from: $0) }
        guard result.ok, let id = answer?.ptyId else {
            if !closed { failed?(Self.why(result, answer, alias: connection.alias)) }
            return
        }
        ptyId = id
        sentSize = ask
        guard !closed else { return close() }
        listen(id)
        shell = answer?.shell
        opened?(answer?.shell ?? "shell")
        if !early.isEmpty {
            _ = send(early, to: id)
            early = Data()
        }
        if size != ask { resize(cols: size.cols, rows: size.rows) }
    }

    private func listen(_ id: String) {
        hold(id)
        guard holds(id) else { return }
        connection.boxReaders[BoxStreams.pty(id)] = { [weak self] data in self?.pushed(data) }
        connection.onSnapshot(BoxStreams.pty(id)) { [weak self] in self?.reattach() }
    }

    package func input(_ bytes: Data) {
        guard !closed, exitCode == nil else { return }
        guard let ptyId else {
            guard early.count + bytes.count <= PtyWire.inputMax else { return say(unsent: Self.tooEarly) }
            early.append(bytes)
            return
        }
        if send(bytes, to: ptyId) { say(unsent: nil) }
    }

    private func send(_ bytes: Data, to ptyId: String) -> Bool {
        var at = bytes.startIndex
        while at < bytes.endIndex {
            let end = bytes.index(at, offsetBy: PtyWire.inputMax, limitedBy: bytes.endIndex) ?? bytes.endIndex
            guard connection.post(StreamWire.encode(PtyInput(ptyId: ptyId, data: bytes[at..<end]))) else {
                say(unsent: "Not sent: \(NodeNames.name(connection.alias)) is offline")
                return false
            }
            at = end
        }
        return true
    }

    static let tooEarly = "Not sent: too much typed before the shell opened"

    package func resize(cols: Int, rows: Int) {
        guard PtyWire.validSize(cols, rows) else { return }
        size = (cols, rows)
        guard let ptyId, exitCode == nil, sentSize.map({ $0 != (cols, rows) }) ?? true else { return }
        if connection.post(StreamWire.encode(PtyResize(ptyId: ptyId, cols: cols, rows: rows))) { sentSize = (cols, rows) }
    }

    package func leave() {
        closed = true
        if let waitingKey { connection.onSnapshot(waitingKey, nil) }
        guard let ptyId else { return }
        stopListening(ptyId)
    }

    package func close() {
        closed = true
        if let waitingKey { connection.onSnapshot(waitingKey, nil) }
        guard let ptyId else { return }
        stopListening(ptyId)
        if exitCode == nil { connection.post(StreamWire.encode(PtyClose(ptyId: ptyId))) }
    }

    private func pushed(_ data: Data) {
        guard !closed else { return }
        let decoder = JSONDecoder()
        switch StreamWire.type(data) {
        case PtyOutput.type:
            guard let out = try? decoder.decode(PtyOutput.self, from: data), var bytes = out.bytes else { return }
            let reset = out.reset == true
            if !reset {
                if out.seq < stood { bytes = bytes.dropFirst(Int(min(stood - out.seq, Int64(bytes.count)))) }
                guard !bytes.isEmpty else { return }
            }
            stood = max(stood, out.seq) + Int64(bytes.count)
            if reset { stood = out.seq + Int64(bytes.count) }
            output?(bytes, reset)
        case PtyState.type:
            guard let state = try? decoder.decode(PtyState.self, from: data) else { return }
            busy = state.busy
        case PtyExit.type:
            guard let end = try? decoder.decode(PtyExit.self, from: data), exitCode == nil else { return }
            exitCode = end.code
            busy = false
            if let ptyId { stopListening(ptyId) }
            exited?(end.code)
        default:
            break
        }
    }

    private func reattach() {
        guard let ptyId, !closed, exitCode == nil else { return }
        let after = stood
        let size = size
        Task {
            let (result, raw) = await connection.commandRaw {
                StreamWire.encode(PtyAttach(id: $0, ptyId: ptyId, after: after, cols: size.cols, rows: size.rows))
            }
            let answer = raw.flatMap { try? JSONDecoder().decode(PtyResult.self, from: $0) }
            if result.ok { sentSize = size }
            guard !result.ok, answer?.gone == true, !closed, exitCode == nil else { return }
            exitCode = -1
            stopListening(ptyId)
            failed?("This terminal ended on \(NodeNames.name(connection.alias))")
            exited?(-1)
        }
    }

    private static func why(_ result: LinkMessage.Result, _ answer: PtyResult?, alias: String) -> String {
        let message = answer?.message ?? result.message
        if result.code == .invalid, message == nil || message == "That message isn't one this box reads." || message == LinkPolicy.unknownBefore
            || message == LinkPolicy.unknownCommand {
            return "\(NodeNames.name(alias)) needs an update for terminals"
        }
        if result.code == .deniedControl { return "Terminals need a grant with full control on \(NodeNames.name(alias))" }
        return message ?? "\(NodeNames.name(alias)) couldn't start a shell"
    }
}

extension HostConnection {
    package func leftShells() async -> [PtyListed.Entry] {
        guard isOnline, caps.contains(PtyWire.listCap) else { return [] }
        let (result, raw) = await commandRaw { StreamWire.encode(PtyList(id: $0)) }
        guard result.ok, let raw, let listed = try? JSONDecoder().decode(PtyListed.self, from: raw) else { return [] }
        return listed.ptys.filter { !BoxPty.held(alias, $0.ptyId) }
    }
}
