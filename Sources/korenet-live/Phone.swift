// korenet-live's J7: a second identity on the box with a lesser grant than this Mac's, as the
// Android app joins it: a phone (read+ask). It dials from the suite's own tailnet node, enrolls
// (the box leaves it pending), is allowed by an admin step, and links; then what only a full-grant
// Mac may ask is asked by it, and each is refused. Restore removes it as it removes korenet-live.
#if os(macOS)
import Darwin
import Foundation
import HostClient
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet
import src

final class BoxPhone: @unchecked Sendable {
    static let name = "korenet-live-phone"
    let device = UUID()
    let key = SoftwareIdentity()
    let raise = SoftwareIdentity()
    let folder: URL

    /// What a dial needs: the tailnet, the box's address and WhoIs, this node's key, the box's record.
    struct Facts: @unchecked Sendable {
        var tailnet: any Tailnet
        var address: String
        var who: TailnetWhoIs
        var nodeKey: String
        var box: DeviceRecord
    }

    init(folder: URL) { self.folder = folder }

    /// How a session went: established or not, how it closed, and what the box said on it.
    struct Ran: Sendable {
        var up = false
        var closed: String?
        var messages: [[String: String]] = []
    }

    /// One session (an enroll's when `enroll`): its handshake, the link's hello at the box's
    /// challenge, `sends` once welcomed, then its messages until `done` holds of them or `within`
    /// passes. Blocks: off the main actor.
    func dial(_ f: Facts, enroll: Bool, sends: [Data] = [], within: Double = 20, done: @escaping ([[String: String]]) -> Bool = { _ in false }) -> Ran {
        var ran = Ran()
        guard let fd = try? f.tailnet.dial(f.address, port: NetListener.port) else {
            ran.closed = "no dial"
            return ran
        }
        let book = DeviceBook(url: folder.appendingPathComponent("phone-\(UUID().uuidString.prefix(6)).json"))
        _ = try? book.update { $0 = [f.box] }
        var setup = NetSession.Client(
            local: NetLocal(device: device, kind: .phone, nodeKey: f.nodeKey, signer: key), route: .tailnet,
            peer: NetPeerFacts(nodeKey: f.who.node.key, userId: f.who.userId), book: book, server: f.box.id, service: "link")
        if enroll { setup.enroll = .init(name: Self.name, kind: .phone, identityKey: key.publicKey, raiseKey: raise.publicKey) }
        let session = NetSession(fd: fd, role: .client(setup))
        defer { session.close("quit") }
        let end = Date().addingTimeInterval(within)
        var helloed = false, sent = false
        while Date() < end {
            for message in session.pump() {
                guard let object = try? JSONSerialization.jsonObject(with: message.payload) as? [String: Any] else { continue }
                ran.messages.append(object.compactMapValues { value in value as? String ?? (value as? Bool).map { $0 ? "true" : "false" } })
            }
            if case .closed(let why) = session.state {
                ran.closed = why
                return ran
            }
            // The link's own hello answers its challenge; the welcome is the link up.
            if session.established != nil, !helloed, ran.messages.contains(where: { $0["t"] == "challenge" }) {
                helloed = true
                try? session.send(HostWire.hello(build: "korenet-live"), queue: .interactive, stream: NetTransport.stream)
            }
            if !ran.up, ran.messages.contains(where: { $0["t"] == "welcome" }) { ran.up = true }
            if ran.up, !sent {
                sent = true
                for data in sends { try? session.send(data, queue: .interactive, stream: NetTransport.stream) }
                continue
            }
            if ran.up, done(ran.messages) { return ran }
            var poll = pollfd(fd: session.descriptor, events: Int16(POLLIN) | (session.wantsWrite ? Int16(POLLOUT) : 0), revents: 0)
            _ = Darwin.poll(&poll, 1, 200)
        }
        return ran
    }
}

/// The facts for the phone's dials, as this Mac's KoreNet knows the box.
@MainActor func phoneFacts(_ live: Live, _ alias: String) -> BoxPhone.Facts? {
    guard let made = live.net.claimMac(), let mac = try? made(), let id = UUID(uuidString: alias),
        let box = (try? mac.book.record(id)) ?? nil, let nodeKey = live.net.status?.selfNode?.publicKey,
        let peer = live.net.status?.peers.first(where: { box.nodeKeys.contains($0.publicKey) && $0.online }),
        let address = peer.tailscaleIPs.first, let who = try? mac.tailnet.whois(address)
    else { return nil }
    return BoxPhone.Facts(tailnet: mac.tailnet, address: address, who: who, nodeKey: nodeKey, box: box)
}

/// GR1's asks: each a verb only a full grant's Mac may use, by its id (`keep` has none), and the
/// audit kind the box logs when it refuses it.
@MainActor func lesserAsks(macVersion: String) -> [(id: String?, kind: String, data: Data)] {
    var pipe = ControlArgs()
    pipe.argv = ["rsync", "--server", "--sender", "-logDtpre.iLsfxCIvu", ".", boxFolder + "/"]
    return [
        ("pj1", JobWire.ask, StreamWire.encode(JobWire.Ask(id: "pj1", job: .tool, name: "git"))),
        ("pj2", JobWire.ask, StreamWire.encode(JobWire.Ask(id: "pj2", job: .detect))),
        ("pp1", UpdateWire.push, StreamWire.encode(UpdateWire.Push(id: "pp1", version: macVersion, commit: nil, by: BoxPhone.name))),
        ("pu1", UpdateWire.update, StreamWire.encode(UpdateWire.Update(id: "pu1", version: macVersion, by: BoxPhone.name))),
        (nil, UpdateWire.keep, StreamWire.encode(UpdateWire.Keep(on: true, by: BoxPhone.name))),
        ("pt1", PtyOpen.type, StreamWire.encode(PtyOpen(id: "pt1", cwd: boxFolder, cols: 80, rows: 24))),
        ("pc1", "chat.call", StreamWire.encode(ChatCall(id: "pc1", chatId: "korenet-live-none", command: .interrupt))),
        ("pf1", ControlKind.pipeOpen.rawValue, HostWire.command(id: "pf1", .control(.pipeOpen, pipe))),
    ]
}

/// What in an answer says the verb ran: a pty, a pipe's ticket, a job's output, an ok.
func ranAnyway(_ said: [String: String]) -> String? {
    if said["ok"] == "true" { return "ok" }
    if said["ptyId"] != nil { return "a pty" }
    if said["ticket"] != nil { return "a ticket" }
    if said["t"] == JobWire.result, said["refused"] != "true" { return "job output" }
    return nil
}

@MainActor
func phoneCases(_ suite: Suite, _ live: Live, _ admin: Admin, alias: String, scratch: URL, macVersion: String) async {
    let phone = BoxPhone(folder: scratch)
    let bin = "~/.local/bin"
    let asks = lesserAsks(macVersion: macVersion)
    // Two dials in all (the enroll's, then the link that asks everything), for the box's limit of
    // a few connections a minute from one source.
    var asked: BoxPhone.Ran?
    var since = "", pid = ""
    await suite.run("J7a", "jobs", "a second identity, a phone: pending on the box, allowed there as read+ask, linked", owner: "Remote", within: 150) {
        guard let facts = phoneFacts(live, alias) else { return .fail("no facts for a dial: " + live.describe(alias)) }
        let first = await Task.detached { phone.dial(facts, enroll: true) }.value
        guard !first.up, first.closed == "bye " + NetControl.Reason.unknown else { return .fail("its enroll: up=\(first.up) closed=\(first.closed ?? "-")") }
        let allowed = await admin.run("phone", "allow this run's test phone (\(BoxPhone.name), pending since its dial)", [
            "\(bin)/kore-host devices allow \"$(\(bin)/kore-host devices | awk -F'\\t' '$1==\"pending\" && $3==\"\(BoxPhone.name)\" {print $2; exit}')\"",
            "echo phone=$(\(bin)/kore-host devices | grep -v '^pending' | grep '\(BoxPhone.name)' | cut -f3-4 | tr '\\t' _)",
            "echo since=$(date +%s)",
            "echo pid=$(systemctl --user show -p MainPID --value kore-host)",
        ])
        guard allowed.ok, let grant = echoed("phone", allowed.out), grant == "phone_read+ask" else { return .fail("allow: " + allowed.out.suffix(200)) }
        since = echoed("since", allowed.out) ?? ""
        pid = echoed("pid", allowed.out) ?? ""
        let ids = asks.compactMap(\.id)
        let ran = await Task.detached {
            phone.dial(facts, enroll: false, sends: asks.map(\.data), within: 40) { messages in ids.allSatisfy { id in messages.contains { $0["id"] == id } } }
        }.value
        asked = ran
        guard ran.up else { return .fail("its link: closed \(ran.closed ?? "-")") }
        return .pass("allowed as \(grant), linked")
    }
    /// What the phone was told for `id`.
    func answer(_ id: String) -> [String: String]? { asked?.messages.first { $0["id"] == id } }
    await suite.run("J7b", "jobs", "the phone's host.job (a tool install) is refused: setting a box up is a full-grant Mac's", owner: "Remote") {
        guard asked?.up == true else { return .skip("the phone isn't linked") }
        guard let said = answer("pj1") else { return .fail("no answer · closed \(asked?.closed ?? "-")") }
        return said["refused"] == "true" && (said["output"] ?? "").contains("full control") ? .pass("“\(said["output"] ?? "")”") : .fail("\(said)")
    }
    await suite.run("J7c", "upgrade", "the phone's push of a build is refused: a full-grant Mac's only", owner: "Remote") {
        guard asked?.up == true else { return .skip("the phone isn't linked") }
        guard let said = answer("pp1") else { return .fail("no answer · closed \(asked?.closed ?? "-")") }
        return (said["line"] ?? "").contains("full control") ? .pass("“\(said["line"] ?? "")”") : .fail("\(said)")
    }
    await suite.run("J7d", "upgrade", "the phone's ask to update the box is refused: a full grant's only", owner: "Remote") {
        guard asked?.up == true else { return .skip("the phone isn't linked") }
        guard let said = answer("pu1") else { return .fail("no answer · closed \(asked?.closed ?? "-")") }
        return (said["line"] ?? "").contains("full control") ? .pass("“\(said["line"] ?? "")”") : .fail("\(said)")
    }
    await suite.run("J7e", "jobs", "a read+ask Mac (not a phone), and a second install while one runs", owner: "Remote") {
        .skip("the box allows a Mac only with read+ask+run (no lesser Mac grant by its CLI); a second install needs a long install (the owner's yes)")
    }
    await suite.run("GR1", "net-safety", "a lesser grant (the phone) asks every full-grant verb: each refused, audited on the box, none ran", owner: "Remote", within: 120) {
        guard let ran = asked, ran.up else { return .skip("the phone isn't linked") }
        guard !since.isEmpty else { return .fail("no start time from the box") }
        let look = await admin.run("audit", "read the box's audit lines for the phone's asks, and whether kore-host restarted", [
            "echo denied=$(journalctl --user -u kore-host --since @\(since) --no-pager -o cat | grep 'audit denied' | grep -o 'kind=[^ ]*' | cut -d= -f2 | sort -u | paste -sd, -)",
            "echo pid=$(systemctl --user show -p MainPID --value kore-host)",
        ])
        guard look.ok else { return .fail("audit look: " + look.out.suffix(200)) }
        let denied = Set((echoed("denied", look.out) ?? "").split(separator: ",").map(String.init))
        var wrong: [String] = []
        let unaudited = asks.map(\.kind).filter { !denied.contains($0) }
        if !unaudited.isEmpty { wrong.append("no audit line for " + Set(unaudited).sorted().joined(separator: ", ")) }
        for ask in asks {
            guard let id = ask.id else { continue }
            if let said = answer(id), let how = ranAnyway(said) { wrong.append("\(ask.kind) ran: \(how)") }
        }
        if let after = echoed("pid", look.out), after != pid { wrong.append("kore-host restarted (\(pid) → \(after))") }
        let unanswered = asks.filter { $0.id.map { answer($0) == nil } ?? false }.map(\.kind)
        if !unanswered.isEmpty { wrong.append("no answer to " + unanswered.joined(separator: ", ")) }
        let answered = asks.compactMap(\.id).count - unanswered.count
        let detail = "\(denied.count) audited (\(denied.sorted().joined(separator: ", "))), \(answered)/\(asks.compactMap(\.id).count) answered"
        return wrong.isEmpty ? .pass(detail) : .fail(wrong.joined(separator: "; ") + " · " + detail)
    }
}
#endif
