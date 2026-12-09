import Foundation
import HostClient
import KoreNet
import KoreTrust
import KoreUI
import LinkProtocol
import src

@MainActor
package final class PhoneLink {
    package let id: UUID
    package private(set) var record: DeviceRecord
    package let connection: PhoneConnection
    let peer: LinkPeer
    private let gate: LinkRaiseGate
    private unowned let net: MacNet
    private let resumed: Bool
    private var started = false
    package private(set) var ended = false
    package private(set) var parked = false
    static let onlineReason = "online"

    init(net: MacNet, record: DeviceRecord, connection: PhoneConnection, binding: Data, resumed: Bool) {
        self.net = net
        id = record.id
        self.record = record
        self.connection = connection
        self.resumed = resumed
        let sink = LinkSink(queue: connection.queue) { [connection] data in connection.write(data) }
        let client = LinkFeed.Client(sink: sink, full: false, phone: true)
        client.holding = true
        peer = LinkPeer(grant: .phone, feed: net.feed, client: client)
        gate = LinkRaiseGate(binding: binding, clock: net.clock)
        let who = record.id.uuidString.lowercased()
        peer.who = who
        peer.ends = { [weak self] reason in self?.end(reason.rawValue) }
        net.feed.attach(client)
        sink.send(.welcome(Self.welcome()))
    }

    static func welcome() -> LinkMessage.Welcome {
        LinkMessage.Welcome(
            proto: LinkProto.version, epoch: LinkRun.epoch, host: .init(name: Host.current().localizedName ?? "Mac", koreVersion: LinkHost.version),
            providers: LinkSnapshot.providers(), policy: .init(sendMaxLevel: LinkPolicy.sendMaxLevel, control: .standard),
            caps: ["tx", "attn", "blob", "commands", "control", "raise", "history", "diff", "group", "board", "copyVia", LinkZip.cap, DraftFile.cap])
    }

    package var client: LinkFeed.Client { peer.client }

    func begin(cursors: [String: KoreTrust.JSONValue]?) {
        guard !started, !ended else { return }
        started = true
        if record.isPaused { return park() }
        let rev = resumed ? LinkResume.rev(cursors) : nil
        if let rev, let kept = net.retained(id, rev: rev) {
            client.sink.adopt(kept)
            NetAudit.line("resume", ["device": id.uuidString.lowercased(), "from": "rev"])
        }
        net.feed.release(client)
        net.feed.tick()
        let aid = resumed ? net.feed.attentionResume(LinkResume.aid(cursors)) : nil
        client.sink.send(net.feed.attentionState(after: aid ?? 0))
    }

    func beginIfWaiting() { begin(cursors: nil) }

    var waitsForCursors: Bool { resumed && !started }

    func take(_ incoming: [PhoneConnection.Incoming], record now: DeviceRecord?, cursorsSettled: Bool, cursors: [String: KoreTrust.JSONValue]?) {
        guard !ended else { return }
        guard let now, now.identityKey == record.identityKey else {
            NetAudit.line("revoke", ["device": id.uuidString.lowercased()])
            return end(LinkMessage.ByeReason.revoked.rawValue)
        }
        record = now
        if now.isPaused, started { park() } else if !now.isPaused, parked { return unpark() }
        if !started, cursorsSettled || !resumed { begin(cursors: cursors) }
        for item in incoming where !ended {
            if parked {
                switch item {
                case .leave, .link(.bye): break
                default: continue
                }
            }
            switch item {
            case .invalid:
                return end(LinkMessage.ByeReason.invalid.rawValue)
            case .raise(let raise):
                self.raise(raise)
            case .leave(let id):
                return leave(id)
            case .rekeyResult(let result):
                rekeyAnswered(result)
            case .serviceAnswer(let answer):
                Self.serviceAnswered?(id, answer)
            case .usageSince(let ask):
                NetAudit.line("denied", ["device": self.id.uuidString.lowercased(), "kind": UsageWire.since])
                tell((try? JSONEncoder().encode(UsageWire.Page(id: ask.id, lines: [], cursor: ask.cursor ?? 0, more: false))) ?? Data())
            case .link(.bye):
                return end(LinkMessage.ByeReason.quit.rawValue)
            case .link(let message):
                link(message)
            }
        }
    }

    package static var serviceAnswered: (@MainActor (UUID, ServiceWire.Answer) -> Void)?

    private var rekeyAsk: String?
    package private(set) var keyNote: String?

    func offerRekey() {
        guard !ended, !parked, !record.isPaused, rekeyAsk == nil, let handover = net.keyHandover, handover.waits(id),
              let ask = try? handover.ask(at: net.clock()) else { return }
        rekeyAsk = ask.id
        client.sink.sendRaw(DevicesWire.encode(ask))
    }

    private func rekeyAnswered(_ result: RekeyWire.Result) {
        guard result.id == rekeyAsk, let handover = net.keyHandover else { return }
        rekeyAsk = nil
        let who = id.uuidString.lowercased()
        if result.ok {
            handover.taken(by: id)
            keyNote = nil
            NetAudit.line("rekey", ["device": who, "ok": "1"])
            end(LinkMessage.ByeReason.rekeyed.rawValue)
        } else {
            keyNote = result.message ?? "refused this Mac's new key"
            NetAudit.line("rekey", ["device": who, "ok": "0", "why": result.message])
            Devices.shared.changed()
        }
    }

    private var logWaits: [String: CheckedContinuation<(offset: Int, total: Int, text: String)?, Never>] = [:]

    package func logs(wait: Duration = .seconds(15)) async -> String? {
        let id = UUID().uuidString.lowercased()
        var text = ""
        while !ended {
            let at = text.utf16.count
            let piece: (offset: Int, total: Int, text: String)? = await withCheckedContinuation { waiting in
                logWaits[id] = waiting
                peer.client.sink.send(.logsGet(id: id, offset: at))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: wait)
                    self?.logWaits.removeValue(forKey: id)?.resume(returning: nil)
                }
            }
            guard let piece, piece.offset == at else { return nil }
            text += piece.text
            if text.utf16.count >= piece.total || piece.text.isEmpty { return text }
        }
        return nil
    }

    private func link(_ message: LinkMessage) {
        if case .logsChunk(let id, let offset, let total, let text) = message {
            logWaits.removeValue(forKey: id)?.resume(returning: (offset, total, text))
            return
        }
        if case .cmd(let id, .control(let kind, _)) = message, MacPeerLink.loginKinds.contains(kind) {
            peer.client.sink.send(.result(.init(id: id, ok: false, code: .deniedControl, message: LinkLogins.ownerOnly)))
            return
        }
        if case .cmd(_, let command) = message, Self.creates(command) {
            NetAudit.line("create", ["device": self.id.uuidString.lowercased(), "kind": command.type])
        }
        peer.received(message)
    }

    static func creates(_ command: LinkCommand) -> Bool {
        switch command {
        case .new: true
        case .control(let kind, _): kind == .chatNew || kind == .windowOpen || kind == .windowReopen
        default: false
        }
    }

    private func raise(_ incoming: LinkRaiseWire.Incoming) {
        let who = id.uuidString.lowercased()
        switch incoming {
        case .challenge(let ask):
            client.sink.sendRaw(gate.challenge(ask))
        case .raise(let id, let signed):
            if case .refused(let code, let message) = gate.verify(signed, raiseKey: record.raiseKey) {
                NetAudit.line("raise", ["device": who, "mode": signed.modeId, "ok": "0"])
                return client.sink.send(.result(.init(id: id, ok: false, code: code, message: message)))
            }
            NetAudit.line("raise", ["device": who, "mode": signed.modeId, "ok": "1"])
            if let tier = LinkRaiseGate.arsenalTier(signed.modeId) {
                if tier == ArsenalTier.device.rawValue {
                    return client.sink.send(.result(.init(id: id, ok: false, code: .raiseMode, message: LinkPolicy.deviceAtMacLine)))
                }
                peer.performControl(id, .chatSetArsenal, ControlArgs(chatId: signed.chatId, tier: tier), raised: true)
            } else {
                client.sink.send(.result(peer.perform(id, .setMode(chatId: signed.chatId, modeId: signed.modeId), control: .full, fullAccess: true)))
                net.feed.poke()
            }
        case .key(let id, let pub):
            net.newRaiseKey(self, id: id, pub: pub)
        case .malformed(let id, let type):
            client.sink.send(.result(.init(id: type == LinkRaiseWire.raise ? id : "\(type):\(id)", ok: false, code: .invalid)))
        }
    }

    func tell(_ data: Data) {
        guard !ended else { return }
        client.sink.sendRaw(data)
    }

    func answer(_ result: LinkMessage.Result) {
        guard !ended else { return }
        client.sink.send(.result(result))
    }

    func park() {
        guard !parked, !ended else { return }
        parked = true
        net.feed.detach(client)
        client.sink.sendRaw(Data(#"{"t":"paused"}"#.utf8))
        NetAudit.line("park", ["device": id.uuidString.lowercased()])
        net.phoneParked()
    }

    func unpark() {
        guard parked else { return }
        end(Self.onlineReason)
    }

    private func leave(_ resultId: String) {
        let who = id
        do {
            try net.host.book.update { $0.removeAll { $0.id == who } }
        } catch {
            return answer(.init(id: "leave:\(resultId)", ok: false))
        }
        NetAudit.line("leave", ["device": who.uuidString.lowercased()])
        answer(.init(id: "leave:\(resultId)", ok: true))
        end(LinkMessage.ByeReason.quit.rawValue)
        net.phonesChanged()
    }

    package func end(_ reason: String) {
        guard !ended else { return }
        ended = true
        connection.end(reason)
        gone()
    }

    func gone() {
        ended = true
        if !parked { net.feed.detach(client) }
        let id = id
        let net = net
        client.sink.projected { projector in
            DispatchQueue.main.async { MainActor.assumeIsolated { net.retain(id, projector) } }
        }
        net.phoneGone(self)
    }
}
