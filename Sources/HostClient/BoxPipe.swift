import Foundation
import KoreNet
import LinkProtocol
import Tailnet

@MainActor
package enum BoxPipe {
    package static var helper: URL? = locate()
    package static var directory = FileManager.default.temporaryDirectory.appendingPathComponent("kore-pipes", isDirectory: true)

    package static func usable(_ connection: HostConnection) -> Bool {
        connection.isOnline && connection.route == .net && connection.caps.contains(LinkPipe.cap) && helper != nil
    }

    package static func missing(_ connection: HostConnection) -> String? {
        guard connection.isOnline, !connection.caps.contains(LinkPipe.cap) else { return nil }
        return "\(NodeNames.name(connection.alias)) can't copy without SSH yet · update kore-host there, and rsync to 3.2.5 or newer"
    }

    package static func needsUpdate(_ connection: HostConnection) -> String? {
        guard connection.isOnline, connection.route == .net, !connection.caps.contains(LinkPipe.cap) else { return nil }
        return needsUpdateLine(NodeNames.name(connection.alias))
    }

    static func needsUpdateLine(_ name: String) -> String { "\(name) needs a kore-host update to copy over KoreNet · Update it from its card" }

    package static func eCommand(_ connection: HostConnection) -> String? {
        guard usable(connection), let helper else { return nil }
        guard let dial = connection.pipeDial else { return PipeBroker.noPipe(helper: helper.path) }
        let alias = connection.alias
        let broker: PipeBroker
        do {
            broker = try PipeBroker(directory: directory) { [weak connection] words throws(PipeHandshake.Failure) in
                let ticket = try Self.ticket(connection, words)
                let opened: NetTransport.Opened
                do {
                    opened = try dial()
                } catch {
                    throw .closed("\(NodeNames.name(alias)) can't be reached on KoreNet: \(error)")
                }
                let session = NetSession(fd: opened.fd, role: .client(opened.setup))
                try PipeHandshake.open(session, ticket: ticket, within: 20)
                guard case .established(let peer) = session.state else { throw .closed("\(NodeNames.name(alias)) went") }
                return (session, peer)
            }
        } catch {
            HostLog.note(alias, "pipe", "no socket for it: \(error)")
            return PipeBroker.noPipe(helper: helper.path)
        }
        broker.start()
        HostLog.note(alias, "pipe", "rsync over KoreNet")
        KoreNetSwitch.shared?.notePath(connection, why: "pipe path")
        return broker.eCommand(helper: helper.path)
    }

    nonisolated static func ticket(_ connection: HostConnection?, _ words: [String]) throws(PipeHandshake.Failure) -> Data {
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            answer.result = await connection?.pipeOpen(words)
            done.signal()
        }
        guard done.wait(timeout: .now() + 30) == .success else { throw .timedOut }
        switch answer.result {
        case .success(let ticket)?: return ticket
        case .failure(let refusal)?: throw .closed(refusal.message)
        case nil: throw .closed("the box's link went")
        }
    }

    private final class Answer: @unchecked Sendable {
        var result: Result<Data, HostRefusal>?
    }

    static func locate(bundle: URL = Bundle.main.bundleURL, executable: URL? = Bundle.main.executableURL) -> URL? {
        let files = FileManager.default
        if let set = ProcessInfo.processInfo.environment["KORE_PIPE_HELPER"], files.isExecutableFile(atPath: set) { return URL(fileURLWithPath: set) }
        let inApp = bundle.appendingPathComponent("Contents/Helpers/kore")
        if files.isExecutableFile(atPath: inApp.path) { return inApp }
        let beside = executable?.deletingLastPathComponent().appendingPathComponent("kore-command")
        if let beside, files.isExecutableFile(atPath: beside.path) { return beside }
        return nil
    }
}
