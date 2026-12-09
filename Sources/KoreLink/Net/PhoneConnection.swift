import Foundation
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet

package final class PhoneConnection: @unchecked Sendable {
    package enum Event: Sendable {
        case held(DeviceRecord)
        case established(NetPeer, binding: Data)
        case messages([Incoming], record: DeviceRecord?, cursorsSettled: Bool, cursors: [String: KoreTrust.JSONValue]?)
        case closed(String)
    }

    package enum Incoming: Sendable {
        case raise(LinkRaiseWire.Incoming)
        case leave(String)
        case link(LinkMessage)
        case usageSince(UsageWire.Since)
        case rekeyResult(RekeyWire.Result)
        case serviceAnswer(ServiceWire.Answer)
        case invalid
    }

    static func usageSince(_ payload: Data) -> UsageWire.Since? {
        guard let ask = try? JSONDecoder().decode(UsageWire.Since.self, from: payload), ask.t == UsageWire.since else { return nil }
        return ask
    }

    private struct Leave: Decodable {
        var t: String
        var id: String
    }

    static func rekeyResult(_ payload: Data) -> RekeyWire.Result? {
        guard payload.count <= 1024, payload.range(of: Data(RekeyWire.result.utf8)) != nil,
              let result = DevicesWire.decode(RekeyWire.Result.self, payload), result.t == RekeyWire.result, result.id.count <= 64 else { return nil }
        return result
    }

    static func serviceAnswer(_ payload: Data) -> ServiceWire.Answer? {
        guard payload.count <= 1024, payload.range(of: Data(ServiceWire.answer.utf8)) != nil,
              let answer = DevicesWire.decode(ServiceWire.Answer.self, payload), answer.t == ServiceWire.answer, answer.id.count <= 64 else { return nil }
        return answer
    }

    static func leave(_ payload: Data) -> String? {
        guard payload.count <= 256, payload.range(of: Data(#""t":"leave""#.utf8)) != nil,
              let message = try? JSONDecoder().decode(Leave.self, from: payload), message.t == "leave", !message.id.isEmpty, message.id.count <= 64
        else { return nil }
        return message.id
    }

    static let backlogMax = 8 << 20
    static let stream: UInt32 = 1

    package let queue: DispatchQueue
    package let remote: String
    package let whois: TailnetWhoIs
    package let firstSeen: Date
    private let session: NetSession
    private let book: DeviceBook
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var timer: DispatchSourceTimer?
    private var device: UUID?
    private var record: DeviceRecord?
    private var told = Told()
    private let events: @Sendable (Event) -> Void
    private let clock: @Sendable () -> Date

    private struct Told {
        var held = false
        var established = false
        var closed = false
        var settled = false
    }

    package init(
        fd: Int32, setup: NetSession.Server, remote: String, whois: TailnetWhoIs, firstSeen: Date, clock: @escaping @Sendable () -> Date,
        events: @escaping @Sendable (Event) -> Void
    ) {
        queue = DispatchQueue(label: "dev.kore.phone")
        self.remote = remote
        self.whois = whois
        self.firstSeen = firstSeen
        self.clock = clock
        self.events = events
        book = setup.book
        session = NetSession(fd: fd, role: .server(setup), clock: clock)
    }

    package func start() {
        queue.async { [self] in
            guard let watched = Self.dup(session.descriptor) else { return close(NetControl.Reason.limit) }
            let source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: queue)
            source.setCancelHandler { Darwin.close(watched) }
            source.setEventHandler { [weak self] in self?.pump() }
            reader = source
            session.start()
            source.resume()
            arm()
        }
    }

    package func admit(_ record: DeviceRecord?, reason: String = NetControl.Reason.refused) {
        queue.async { [self] in
            session.admit(record, reason: reason)
            pump()
        }
    }

    package let linkBytes = LinkBytes()
    private var zipOut = false

    package func write(_ data: Data) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !told.closed else { return }
        let out = zipOut ? LinkZip.pack(data) : data
        linkBytes.sent(data, wire: out.count)
        do {
            try session.send(out, queue: .interactive, stream: Self.stream)
        } catch {
            return finish()
        }
        guard session.backlog <= Self.backlogMax else { return close(NetControl.Reason.limit) }
        arm()
    }

    package func end(_ reason: String) { queue.async { [self] in close(reason) } }

    private func close(_ reason: String) {
        guard !told.closed else { return }
        session.close(reason)
        finish()
    }

    private func pump() {
        guard !told.closed else { return }
        let messages = session.pump()
        switch session.state {
        case .handshaking:
            if !told.held, let record = session.heldRecord {
                told.held = true
                events(.held(record))
            }
        case .established(let peer):
            if !told.established {
                told.established = true
                device = peer.record.id
                record = peer.record
                if session.hello?.linkCaps?.contains(LinkZip.cap) == true { zipOut = true }
                events(.established(peer, binding: session.bindingDigest ?? Data()))
            }
            var incoming: [Incoming] = []
            for message in messages {
                guard let payload = try? LinkZip.unpack(message.payload, max: LinkFrame.inboundMax) else {
                    incoming.append(.invalid)
                    continue
                }
                linkBytes.received(payload, wire: message.payload.count)
                if LinkBytes.type(payload) == LinkZip.capsType {
                    if LinkZip.saysCaps(payload) { zipOut = true }
                    continue
                }
                if let id = Self.leave(payload) {
                    incoming.append(.leave(id))
                } else if let raise = LinkRaiseWire.incoming(payload) {
                    incoming.append(.raise(raise))
                } else if let ask = Self.usageSince(payload) {
                    incoming.append(.usageSince(ask))
                } else if let result = Self.rekeyResult(payload) {
                    incoming.append(.rekeyResult(result))
                } else if let answer = Self.serviceAnswer(payload) {
                    incoming.append(.serviceAnswer(answer))
                } else if let decoded = try? LinkMessage.decode(payload) {
                    incoming.append(.link(decoded))
                } else {
                    incoming.append(.invalid)
                }
            }
            let settled = !session.awaitingCursors
            if !incoming.isEmpty || (settled && !told.settled) {
                told.settled = told.settled || settled
                if let device {
                    do {
                        record = try book.record(device)
                    } catch {}
                }
                events(.messages(incoming, record: record, cursorsSettled: settled, cursors: session.cursors))
            }
        case .closed:
            break
        }
        if case .closed(let reason) = session.state { return finish(reason) }
        arm()
    }

    private func arm() {
        guard !told.closed else { return }
        if session.canWrite {
            if writer == nil, let watched = Self.dup(session.descriptor) {
                let source = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: queue)
                source.setCancelHandler { Darwin.close(watched) }
                source.setEventHandler { [weak self] in self?.pump() }
                writer = source
                source.resume()
            }
        } else {
            writer?.cancel()
            writer = nil
        }
        timer?.cancel()
        timer = nil
        if let deadline = session.deadline {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + max(0, deadline.timeIntervalSince(clock())) + 0.05)
            source.setEventHandler { [weak self] in self?.pump() }
            timer = source
            source.resume()
        }
    }

    private func finish(_ reason: String? = nil) {
        guard !told.closed else { return }
        told.closed = true
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        timer?.cancel()
        timer = nil
        let why: String
        if let reason {
            why = reason
        } else if case .closed(let reason) = session.state {
            why = reason
        } else {
            why = "closed"
        }
        events(.closed(why))
    }

    private static func dup(_ fd: Int32) -> Int32? {
        let copy = Darwin.dup(fd)
        return copy >= 0 ? copy : nil
    }

    func pumpNow() { queue.sync { pump() } }
}
