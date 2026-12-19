import AppKit
import Foundation
import KoreCore
import KoreUI
import LinkProtocol
import src

@MainActor
package final class LinkHost {
    package private(set) static var current: LinkHost?

    static var connectWithin: TimeInterval = 30
    static let helloWithin: TimeInterval = 10

    package let run: LinkRun
    package var name: String { run.name }
    package let socketPath: String
    package let secret: Data
    private let queue = DispatchQueue(label: "dev.kore.link")
    private let sinkQueue = DispatchQueue(label: "dev.kore.link.sink")
    private let listener: LinkListener
    private var mark: LinkMark { run.mark }
    private let feed: LinkFeed

    private var session: Session?
    package var tickTimes: [Duration] { feed.tickTimes }

    private final class Session {
        let connection: LinkConnection
        let nonce = LinkProof.random(32)
        var peer: LinkPeer?
        var proven: Bool { peer != nil }

        init(connection: LinkConnection) { self.connection = connection }
    }

    package static func wake(run: LinkRun, directory: URL = defaultDirectory) throws -> LinkHost {
        if let current { current.end(.disconnected) }
        let host = try LinkHost(run: run, directory: directory)
        current = host
        return host
    }

    package static func wake(
        name: String, requirement: SecRequirement, directory: URL = defaultDirectory, fullControl: Bool = false
    ) throws -> LinkHost {
        var text: CFString?
        SecRequirementCopyString(requirement, [], &text)
        return try wake(
            run: LinkRun.allow(name: name, requirement: requirement, key: (text as String?) ?? "", fullControl: fullControl), directory: directory)
    }

    package static var defaultDirectory: URL { KoreFolders.support.appendingPathComponent("link", isDirectory: true) }

    private init(run: LinkRun, directory: URL, feed: LinkFeed = .shared) throws {
        self.run = run
        self.feed = feed
        secret = Data(base64Encoded: LinkProof.random(32)) ?? Data()
        if let stale = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for file in stale where file.hasSuffix(".sock") { unlink(directory.appendingPathComponent(file).path) }
        }
        let token = LinkProof.random(9).replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        socketPath = directory.appendingPathComponent("\(token).sock").path
        listener = try LinkListener(path: socketPath, queue: queue)
        let pinned = PinnedRequirement(run.requirement)
        listener.start { [weak self] fd in
            guard LinkIdentity.peerPasses(fd, pinned.value) else {
                Darwin.close(fd)
                return
            }
            LinkHost.onMain { self?.accepted(fd) }
        }
        UILog.event("link-woken", [:])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectWithin) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, LinkHost.current === self, !self.linked, self.session == nil else { return }
                self.end(.disconnected)
            }
        }
    }

    package func end(_ reason: LinkMessage.ByeReason) {
        guard LinkHost.current === self else { return }
        LinkHost.current = nil
        if let session {
            if let peer = session.peer { feed.detach(peer.client) }
            let connection = session.connection
            let bye = try? LinkMessage.bye(reason).encoded()
            sinkQueue.async { connection.finish(after: bye) }
        }
        session = nil
        listener.close()
        feed.layoutChanged = nil
        feed.swept = nil
        Workspace.showLinkMark(nil)
        LinkPanel.closePopup()
        UILog.event("link-ended", ["reason": reason.rawValue])
    }

    nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    private func accepted(_ fd: Int32) {
        guard LinkHost.current === self, session == nil else {
            Darwin.close(fd)
            return
        }
        let connection = LinkConnection(
            fd: fd, queue: queue,
            onFrames: { [weak self] frames in LinkHost.onMain { self?.received(frames) } },
            onClose: { [weak self] oversize in LinkHost.onMain { self?.dropped(oversize: oversize) } },
            onSlow: { [weak self] in LinkHost.onMain { self?.end(.slow) } })
        let session = Session(connection: connection)
        self.session = session
        connection.start()
        send(.challenge(nonce: session.nonce))
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.helloWithin) { [weak self, weak session] in
            MainActor.assumeIsolated {
                guard let self, let session, self.session === session, !session.proven else { return }
                self.refuse(.auth)
            }
        }
    }

    private func dropped(oversize: Bool) {
        guard LinkHost.current === self, let session else { return }
        self.session = nil
        if let peer = session.peer { feed.detach(peer.client) }
        if oversize { return end(.invalid) }
        if session.proven { UILog.event("link-dropped", [:]) }
        end(.disconnected)
    }

    private func refuse(_ reason: LinkMessage.ByeReason) {
        guard let session else { return }
        self.session = nil
        session.connection.finish(after: try? LinkMessage.bye(reason).encoded())
        UILog.event("link-refused", ["reason": reason.rawValue])
    }

    private func send(_ message: LinkMessage) {
        guard let session else { return }
        if let peer = session.peer { return peer.send(message) }
        guard let data = try? message.encoded() else { return }
        session.connection.send(data)
    }

    private func received(_ frames: [Data]) {
        for frame in frames {
            guard let session, LinkHost.current === self else { return }
            guard let message = try? LinkMessage.decode(frame) else {
                return session.proven ? end(.invalid) : refuse(.invalid)
            }
            guard let peer = session.peer else {
                hello(message, session)
                continue
            }
            if case .bye = message {
                return end(.quit)
            }
            peer.received(message)
        }
    }

    private func hello(_ message: LinkMessage, _ session: Session) {
        guard case .hello(let proto, let client, let proof, let commands, _) = message else { return refuse(.invalid) }
        guard proto.major == LinkProto.major else { return refuse(.version) }
        guard LinkProof.check(proof, secret: secret, nonce: session.nonce) else { return refuse(.auth) }
        let connection = session.connection
        let sink = LinkSink(queue: sinkQueue) { data in connection.send(data) }
        let feedClient = LinkFeed.Client(sink: sink, full: run.fullControl, phone: false, sweeps: true)
        let peer = LinkPeer(grant: .companion(run.control), feed: feed, client: feedClient)
        let mark = mark
        peer.did = { mark.record($0) }
        peer.ends = { [weak self] reason in self?.end(reason) }
        peer.who = run.companionID
        session.peer = peer
        run.offer(commands)
        Workspace.showLinkMark(mark)
        feed.layoutChanged = { Workspace.showLinkMark(mark) }
        feed.swept = { Workspace.showLinkMark(mark) }
        UILog.event("link-linked", ["build": String(client.build.prefix(32)), "commands": "\(run.commands.count)"])
        send(
            .welcome(
                .init(
                    proto: LinkProto.version, epoch: LinkRun.epoch, host: .init(name: Host.current().localizedName ?? "Mac", koreVersion: Self.version),
                    providers: LinkSnapshot.providers(), policy: .init(sendMaxLevel: LinkPolicy.sendMaxLevel, control: run.control),
                    caps: ["tx", "attn", "blob", "commands", "control"])))
        feed.attach(feedClient)
        feed.tick()
        send(feed.attentionState(after: nil))
    }

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    static func describe(_ command: LinkCommand, chat: Chat?) -> String {
        let what: String =
            switch command {
            case .send: "Sent a message"
            case .stop: "Stopped"
            case .answer(_, _, let action, _, _):
                switch action {
                case .allow: "Allowed"
                case .deny: "Denied"
                case .approvePlan: "Approved a plan"
                case .keepPlanning: "Kept planning"
                case .submitAnswers: "Answered"
                case .implement: "Implemented the plan"
                case .stay: "Stayed in plan"
                default: "Answered"
                }
            case .setMode: "Lowered the mode"
            case .setPlan(_, let on): on ? "Turned plan on" : "Turned plan off"
            case .planReady(_, let choice): choice == .implement ? "Implemented the plan" : "Stayed in plan"
            case .new: "Started a chat"
            case .control(let kind, _): Self.describe(kind)
            case .unknown: "Acted"
            }
        return chat.map { "\(what) · \($0.title)" } ?? what
    }

    static func describe(_ kind: ControlKind) -> String {
        switch kind {
        case .chatRename: "Renamed"
        case .chatClose: "Closed"
        case .chatSelect: "Showed"
        case .chatSetModel: "Changed the model"
        case .chatSetEffort: "Changed the effort"
        case .chatSetFast: "Changed fast mode"
        case .chatCompact: "Compacted"
        case .chatSetAutoCompact: "Changed auto-compact"
        case .chatFork: "Forked"
        case .chatRollback: "Went back to a message"
        case .chatRetry: "Retried"
        case .chatContinue: "Continued"
        case .chatSendAtReset: "Set a message for the reset"
        case .chatCancelContinue: "Cancelled the continue"
        case .chatNew: "Started a chat"
        case .chatSetDraft: "Changed the draft"
        case .tabMove: "Moved a tab"
        case .tabReopen: "Reopened a tab"
        case .groupSet, .groupEdit, .groupUngroup: "Changed a tab group"
        case .groupClose: "Closed a tab group"
        case .boardNew: "Made a board"
        case .boardAttach, .boardDetach, .boardSection: "Changed a board"
        case .boardClose: "Closed a board"
        case .windowOpen: "Opened a folder"
        case .windowReopen: "Reopened a window"
        case .windowClose: "Closed a window"
        case .windowShown: "Showed a tab"
        case .historyOpen: "Opened a past chat"
        case .historyRename: "Renamed a past chat"
        case .historyArchive: "Archived a past chat"
        case .macStayAwake: "Changed Stay awake"
        case .accountSignIn: "Started a sign-in"
        case .accountSubmit: "Sent a sign-in code"
        case .accountCancel: "Cancelled a sign-in"
        case .accountSwitch: "Switched login"
        case .accountRemove: "Removed a login"
        case .accountSignOut: "Signed out"
        case .accountRefresh, .accountList, .accountUsage: "Read the account"
        case .accountPrivacy: "Changed email privacy"
        case .chatSetArsenal: "Changed Arsenal"
        case .chatSetPlanAllow: "Changed Allow commands in Plan"
        case .arsenalStopAll: "Stopped agent control"
        case .arsenalSwitch: "Turned Arsenal on"
        case .foldersList, .folderAdd, .folderTrust, .authGh, .syncWatch, .syncUnwatch, .syncTree, .layoutImport, .layoutRollback, .chatReminder, .attnAck, .fsList, .fsRead, .fsMkdir, .fsWrite, .fsCreate, .fsRename, .fsDelete, .fsSearch, .fsWatch, .fsCopy, .fsCount, .fsCancel,
            .chatRelease, .chatAdopt, .chatMirror, .syncFlush, .chatCopy, .chatAdoptCopy, .windowSide, .syncApply, .fsStat, .fsFind, .fsUsage, .fsWork:
            "Acted"
        case .accountImport, .accountExport: "Moved a login"
        case .chatCopyVia: "Copied a chat"
        case .accountFingerprints: "Read the logins"
        case .pipeOpen, .pipeExpect, .pipeSend: "Copied files"
        }
    }

    package var linked: Bool { session?.proven == true }
    var feedClient: LinkFeed.Client? { session?.peer?.client }
    func command(_ id: String) {
        guard linked else { return }
        UILog.event("link-command", [:])
        send(.command(id: id))
    }
    package var recent: [String] { mark.recent }
}
