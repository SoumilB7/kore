import AgentTools
import Foundation
import KoreCore
import KoreTrust
import LinkProtocol
import src

/// A service's message into a chat (`BoxServiceSend`, `ServiceGrant`): answered by the box itself,
/// Mac or no Mac. Its file decides at every send (a revoke takes effect at the next one), and
/// only a file the owner allowed on an owner device's card, signed by that device's key in this
/// box's device book and made for this box, sends (`ServicePasses`). A caller under a chat's CLI,
/// or one whose parents can't be read, never sends as a service; a service with `--from` sends
/// only from that program. The chat is named by its id, opened when it's closed, and the message
/// carries the service's tag in the chat's record (`MessageSender.service`). Every attempt counts
/// against the service's and the box's minute (`ServiceLimits`); each send is a journal line, a
/// burst of refusals one.
extension HostDaemon {
    /// A service's messages a minute, as a chat's (`ArsenalRules.sendsPerMinute`).
    nonisolated static let serviceSendsPerMinute = ServiceLimits.perMinute

    /// The refusal for a name with no grant here, a wrong secret, a revoked grant or one the owner
    /// didn't allow: one line for all, so a guess learns nothing.
    nonisolated static let serviceDeniedLine = "This service has no grant here: kore-host allow <name> --service (you Allow it on your Mac or phone), then send with --as <name>."
    nonisolated static let serviceChatLine = "A chat sends with its own kore tools, never as a service."
    nonisolated static let serviceUnknownLine = "Kore can't tell which program this is (its parent processes can't be read): not sent."
    nonisolated static func serviceFromLine(_ from: String) -> String { "This service sends only from \(from)." }

    var serviceGrants: ServiceGrantStore { ServiceGrantStore(grants: paths.grants) }

    /// This box's device id: what its services' approvals name.
    var serviceMachine: UUID? { net?.identity.device ?? (try? BoxIdentity.loadOrCreate(paths))?.device }

    /// The key an owner device of this box's book signs approvals with. A phone's counts once
    /// the Mac that added it vouched for it with that Mac's approval key, where this box holds
    /// that key; before it holds one, as the book says (the Mac's first Allow brings it).
    func serviceKey(_ device: UUID) -> Data? {
        guard let record = try? devices.book.record(device) else { return nil }
        guard record.kind == .phone, let issuer = record.issuedBy, let mac = try? devices.book.record(issuer), let held = mac.approvalKey
        else { return ServiceApproval.key(of: record) }
        return ServiceApproval.key(of: record, vouchedBy: held)
    }

    /// Where a process stands: under a chat's CLI, outside every chat, or unknown (fail closed).
    func serviceCaller(_ pid: Int32) -> String? {
        let lineage = GuardRoots.shared.lineage(under: pid, process: GuardHere.process)
        guard lineage.known else { return Self.serviceUnknownLine }
        if case .chat? = lineage.owner { return Self.serviceChatLine }
        return nil
    }

    /// One service send, from the process `peer`.
    func serviceSent(_ ask: BoxServiceSend, peer: Int32) -> BoxToolResult {
        let name = String(ask.service.prefix(64))
        let at = now()
        let store = serviceGrants
        // A try without a good pass counts against the process that tried; a service's send
        // against the service and the box (`ServiceLimits`).
        var key = "pid:\(peer)"
        func said(_ line: Data, chat: String? = nil, bytes: Int? = nil) -> BoxToolResult {
            // A refusal in its own words: the chats' answer would read "denied" as Arsenal off.
            let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
            let result = object["ok"] as? Bool == true
                ? ArsenalRules.result(line, id: "")
                : BoxToolResult(id: "", ok: false, code: object["code"] as? String, text: object["message"] as? String ?? "Not sent.")
            if result.ok {
                HostJournal.note("service send", ["service": name, "chat": chat, "bytes": bytes.map { "\($0)" }, "result": "ok"])
            } else if let more = boxArsenal.serviceLimits.refusal(key, at: at) {
                HostJournal.note(
                    "service send", ["service": key == name ? name : nil, "caller": key == name ? nil : key, "chat": chat, "result": result.code ?? "refused", "more": more > 0 ? "\(more)" : nil])
            }
            return result
        }
        func failed(_ line: String) -> BoxToolResult {
            boxArsenal.serviceLimits.failed(peer, at: at)
            return said(Self.failed(.denied, line))
        }
        if let free = boxArsenal.serviceLimits.blocked(peer, at: at) {
            return said(Self.failed(.limit, "\(ServiceLimits.failuresPerMinute) failed tries a minute at most: " + ArsenalRules.freesUp(free, now: at)))
        }
        guard ServiceGrant.validName(name), let machine = serviceMachine else { return failed(Self.serviceDeniedLine) }
        let grant: ServiceGrant
        switch ServicePasses.check(store, name: name, pass: ask.pass, machine: machine, key: serviceKey) {
        case .none:
            return failed(Self.serviceDeniedLine)
        case .unapproved(let why):
            serviceIgnored(name, why)
            return failed(Self.serviceDeniedLine)
        case .sends(let found):
            grant = found
        }
        if let refusal = serviceCaller(peer) { return failed(refusal) }
        // The box's switch off (F9): nothing sends, and it isn't counted as a failed try.
        guard arsenalSwitch.on else { return said(Self.failed(.denied, Self.switchOffLine)) }
        if let from = grant.from, !ServiceCaller.here.runs(from, pid: peer) { return failed(Self.serviceFromLine(from)) }
        key = name
        if let free = boxArsenal.serviceLimits.attempt(name, at: at) {
            return said(Self.failed(.limit, "\(ServiceLimits.perMinute) messages a minute at most a service, \(ServiceLimits.machinePerMinute) for all: " + ArsenalRules.freesUp(free, now: at)))
        }
        let text = ask.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= ArsenalRules.textMax else {
            return said(Self.failed(.invalid, "Say the message, \(ArsenalRules.textMax / 1024) KiB at most."))
        }
        if let refusal = Chat.arsenalRefusal(text) { return said(Self.failed(.refused, refusal.message)) }
        if MessageSender.serviceLed(text) { return said(Self.failed(.refused, Chat.serviceLedRefusal.message)) }
        let target: HostChat
        switch serviceTarget(ask.chat) {
        case .failure(let refused): return said(refused.line)
        case .success(let found): target = found
        }
        guard grant.reaches([target.id]) else {
            return said(Self.failed(.denied, "This service sends only to \(grant.toLine)."), chat: target.id)
        }
        if target.record.closed == true {
            if let free = boxArsenal.serviceLimits.open(name, at: at) {
                return said(Self.failed(.limit, "\(ServiceLimits.opensPerMinute) chats opened a minute at most a service: " + ArsenalRules.freesUp(free, now: at)), chat: target.id)
            }
            if reopen(target.id) == nil { return said(Self.failed(.noChat, "That chat can't be opened now."), chat: target.id) }
        }
        guard let chat = live(target) else { return said(Self.failed(.refused, "That chat can't take a message here now."), chat: target.id) }
        let outcome = chat.arsenalSend(
            MessageSender.serviceText(name, text), from: "service \(name)", sender: MessageSender.service(name, at: at),
            when: SendWhen.of(ask.when, else: .queue))
        armIdle(target)
        broadcast(chats: [target])
        return said(Self.done(outcome, target), chat: target.id, bytes: text.utf8.count)
    }

    /// A file in the services folder that sends nothing (not allowed by the owner, another
    /// machine's, unreadable): one journal line per file as it is.
    func serviceIgnored(_ name: String, _ why: String) {
        let file = serviceGrants.folder.appendingPathComponent(name + ".json")
        let stamp = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        guard boxArsenal.serviceIgnored.insert("\(name):\(stamp)").inserted else { return }
        if boxArsenal.serviceIgnored.count > ServiceLimits.most * 4 { boxArsenal.serviceIgnored = ["\(name):\(stamp)"] }
        HostJournal.audit("service ignored", ["service": name, "reason": why])
    }

    /// The chat a service names: by its id or its CLI session's (full or short), never a title; open
    /// or closed, never archived.
    func serviceTarget(_ ref: String) -> Result<HostChat, Refused> {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        guard !ref.isEmpty, ref.utf8.count <= 128 else { return .failure(Refused(Self.failed(.noChat, "Name the chat by its id."))) }
        let all = chats + closedChats.filter { $0.record.archived != true }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Its CLI session's id, as the Mac and `kore history` give it.
        let wanted = ref.lowercased()
        let bySession = wanted.count >= 8 ? all.filter { $0.record.session?.lowercased().hasPrefix(wanted) == true } : []
        if bySession.count == 1, let found = bySession.first { return .success(found) }
        if bySession.count > 1 { return .failure(Refused(Self.failed(.ambiguous, "Several chats have that session id: give more of it."))) }
        switch AgentRefs.resolveID(ref, chats: all.map { (id: $0.id, title: $0.title) }) {
        case .chat(let id):
            guard let found = byID[id] else { break }
            return .success(found)
        case .byTitle:
            return .failure(Refused(Self.failed(.noChat, "A service names a chat by its id, never a title.")))
        case .ambiguous:
            return .failure(Refused(Self.failed(.ambiguous, "Several chats have that short id: give the full one.")))
        case .itself, .none:
            break
        }
        return .failure(Refused(Self.failed(.noChat, "No chat on this box has the id \u{201C}\(ref.prefix(40))\u{201D}.")))
    }
}

// MARK: Allowing one

/// A service waiting for its owner's Allow: the `kore-host allow` that asked, and the devices asked.
struct HostServiceAsk {
    let approval: ServiceApproval
    let pass: String
    let toTitle: String?
    let replaces: Bool
    let socket: HostSocket
    let asked: [ObjectIdentifier]
    let timer: DispatchWorkItem
}

extension HostDaemon {
    /// How long `kore-host allow` waits for the owner's card (the Mac's card waits 100 s).
    nonisolated static let serviceAskWait: TimeInterval = 110

    nonisolated static let serviceNoOwnerLine =
        "None of your Macs or phones is connected to this box over KoreNet to Allow it: open this box's window in Kore on your Mac, then run this again."
    nonisolated static let serviceTimeoutLine = "No answer on the card in time: nothing was allowed."
    nonisolated static let serviceTooManyLine = "This box keeps \(ServiceLimits.most) services at most: revoke one first."

    /// The owner devices connected now: an owner Mac's full link, a phone's (its link acts, never
    /// full) with its fingerprint key.
    var serviceApprovers: [LinkClient] {
        provenClients.filter { client in
            guard client.control == .full || client.isPhone, let id = client.deviceId, let record = try? devices.book.record(id) else { return false }
            // An owner Mac is asked before the box knows its approval key: its first Allow brings it.
            return serviceKey(id) != nil || (record.kind == .mac && record.owner && !record.isPaused)
        }
    }

    /// `kore-host allow <name> --service …` from `peer`: `--to` resolved to one chat, the card
    /// asked of every owner device connected; answered on `socket` once one answers, or not.
    func serviceAllow(_ ask: BoxServiceAllow, peer: Int32, socket: HostSocket) {
        func refuse(_ text: String) {
            socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: text)))
        }
        var request = ask.request
        if let refusal = serviceCaller(peer) { return refuse(refusal == Self.serviceChatLine ? ServiceCommands.inChatLine : refusal) }
        guard ServiceGrant.validName(request.name) else { return refuse(ServiceGrantError.badName.description) }
        if let from = request.from {
            guard ServiceGrant.validFrom(from), let resolved = ServiceCaller.resolved(from) else {
                return refuse(from.hasPrefix("/") ? "No program at \(from) on this box." : ServiceGrantError.badFrom.description)
            }
            if let why = ServiceCaller.refusal(resolved) { return refuse(why) }
            request.from = resolved
        }
        let store = serviceGrants
        let replaces = store.names().contains(request.name)
        guard replaces || store.count < ServiceLimits.most else { return refuse(Self.serviceTooManyLine) }
        guard GrantStore(paths.grants).load(request.name) == nil else {
            return refuse("A grant is named \(request.name) already: pick another name for the service.")
        }
        var to: (id: String, title: String)?
        if let ref = request.to {
            guard ServiceGrant.validTo(ref) else { return refuse(ServiceGrantError.badChat.description) }
            switch serviceTarget(ref) {
            case .failure(let refused):
                let object = (try? JSONSerialization.jsonObject(with: refused.line)) as? [String: Any]
                return refuse(object?["message"] as? String ?? "No chat on this box has that id.")
            case .success(let found):
                to = (found.id, found.title)
            }
        }
        guard let machine = serviceMachine else { return refuse("This box has no device identity yet: kore-host net on, then try again.") }
        let approvers = serviceApprovers
        guard !approvers.isEmpty else { return refuse(Self.serviceNoOwnerLine) }
        let made = ServicePasses.asked(request, to: to?.id, machine: machine, now: now())
        boxArsenal.serviceSerial += 1
        let id = "s\(boxArsenal.serviceSerial)"
        let timer = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.serviceAskEnded(id, result: BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: Self.serviceTimeoutLine)) }
        }
        boxArsenal.serviceAsks[id] = HostServiceAsk(
            approval: made.approval, pass: made.pass, toTitle: to?.title, replaces: replaces, socket: socket, asked: approvers.map(ObjectIdentifier.init), timer: timer)
        let card = ServiceWire.Ask(id: id, approval: made.approval, toTitle: to?.title, machineName: deviceName, replaces: replaces)
        for client in approvers {
            // An owner Mac this box holds no approval key for hears its Allow teaches it one.
            var asked = card
            if let device = client.deviceId, let record = try? devices.book.record(device), record.kind == .mac, record.approvalKey == nil { asked.learns = true }
            client.sendRaw(BoxTools.encode(asked))
        }
        HostJournal.audit("service asked", ["service": request.name, "to": to?.id, "from": request.from, "replaces": replaces ? "1" : nil, "devices": "\(approvers.count)"])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.serviceAskWait, execute: timer)
    }

    /// An owner device's answer (`ServiceWire.Answer`), from the link it was asked on: allowed,
    /// signed by that device's key in the book, the pass is kept; anything else keeps nothing.
    func serviceAnswered(_ data: Data, from client: LinkClient) {
        guard let answer = try? JSONDecoder().decode(ServiceWire.Answer.self, from: data), let pending = boxArsenal.serviceAsks[answer.id],
            pending.asked.contains(ObjectIdentifier(client))
        else { return }
        let device = client.deviceId
        let name = device.flatMap { try? devices.book.record($0) }?.name ?? "your device"
        guard let by = answer.by, let signature = answer.signature.flatMap({ Data(base64Encoded: $0) }) else {
            HostJournal.audit("service denied", ["service": pending.approval.name, "device": device?.uuidString.lowercased()])
            return serviceAskEnded(answer.id, result: BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: "Not allowed on \(name)."))
        }
        var approval = pending.approval
        approval.by = by
        var learned: String?
        if by == device {
            switch serviceLearnKey(by, answer, approval: approval, signature: signature) {
            case .failure(let refusal):
                HostJournal.audit("service refused", ["service": approval.name, "device": device?.uuidString.lowercased(), "reason": "approval key"])
                return serviceAskEnded(answer.id, result: BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: refusal.line))
            case .success(let print):
                learned = print
            }
        }
        guard by == device, let key = serviceKey(by), approval.verify(signature, key: key) else {
            HostJournal.audit("service refused", ["service": approval.name, "device": device?.uuidString.lowercased(), "reason": "signature"])
            return serviceAskEnded(answer.id, result: BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: "\(name)'s answer didn't check: nothing was allowed."))
        }
        do {
            try serviceGrants.save(ServiceGrant(approval, pass: pending.pass, toTitle: pending.toTitle, signature: signature))
        } catch {
            return serviceAskEnded(answer.id, result: BoxToolResult(id: "", ok: false, code: AgentCode.denied.rawValue, text: "\(error)"))
        }
        HostJournal.audit(
            "service allowed", ["service": approval.name, "device": by.uuidString.lowercased(), "to": approval.to, "from": approval.from, "replaced": pending.replaces ? "1" : nil])
        let grant = ServiceGrant(approval, pass: pending.pass, toTitle: pending.toTitle, signature: signature)
        let line = "allowed service \(approval.name) on \(name): sends to \(grant.toLine)" + (approval.from.map { " from \($0)" } ?? "")
            + (pending.replaces ? " (a new pass: the old one no longer sends)" : "")
            + (learned.map { "\nlearned \(name)'s approval key, print \($0): from now on only that key allows services here (kore-host devices forget-approval \(name) resets it)" } ?? "")
        serviceAskEnded(answer.id, result: BoxToolResult(id: "", ok: true, text: line))
    }

    struct ServiceKeyRefusal: Error { let line: String }

    /// An owner Mac's approval key, with its answer: learned once (vouched by the Mac's Secure
    /// Enclave identity key in the book, never a file key mid-handover, and the approval signed by
    /// it), held after: its print, when learned now. Another key from the same Mac is refused
    /// until the box's console forgets the one it holds.
    func serviceLearnKey(_ by: UUID, _ answer: ServiceWire.Answer, approval: ServiceApproval, signature: Data) -> Result<String?, ServiceKeyRefusal> {
        guard let record = try? devices.book.record(by), record.kind == .mac, record.owner,
            let offered = answer.approvalKey.flatMap({ Data(base64Encoded: $0) })
        else { return .success(nil) }
        if let held = record.approvalKey {
            return held == offered ? .success(nil) : .failure(.init(line: "This box holds another approval key for \(record.name): if that Mac's key changed, run kore-host devices forget-approval \(record.name) on the box, then allow again."))
        }
        guard record.enclaveKey == true else {
            return .failure(.init(line: "This box still holds \(record.name)'s older key, not its Secure Enclave key: it learns the approval key once that Mac has linked here again (its key moves then), then allow again."))
        }
        guard approval.verify(signature, key: offered), let proof = answer.keyProof.flatMap({ Data(base64Encoded: $0) }),
            IdentityProof.verify(proof, over: ServiceApproval.keyDigest(device: by, key: offered), key: record.identityKey)
        else { return .failure(.init(line: "\(record.name)'s answer didn't check: nothing was allowed.")) }
        do {
            _ = try devices.book.update { devices in
                guard let at = devices.firstIndex(where: { $0.id == by }) else { throw TrustError.unknownDevice }
                devices[at].approvalKey = offered
            }
        } catch {
            return .failure(.init(line: "\(record.name)'s approval key couldn't be kept: \(error)."))
        }
        let print = ServiceApproval.keyPrint(offered)
        HostJournal.audit("service approval key", ["device": by.uuidString.lowercased(), "how": "learned", "print": print])
        return .success(print)
    }

    /// The ask answered, timed out or its `kore-host allow` gone: the devices still showing the
    /// card are told it's over.
    func serviceAskEnded(_ id: String, result: BoxToolResult?) {
        guard let pending = boxArsenal.serviceAsks.removeValue(forKey: id) else { return }
        pending.timer.cancel()
        if let result { pending.socket.send(BoxTools.encode(result)) }
        let over = BoxTools.encode(ServiceWire.Answer(id: id, by: nil, signature: nil))
        for client in provenClients where pending.asked.contains(ObjectIdentifier(client)) { client.sendRaw(over) }
    }

    /// `kore-host allow` went before an answer.
    func serviceAskerGone(_ socket: HostSocket) {
        for (id, pending) in boxArsenal.serviceAsks where pending.socket === socket { serviceAskEnded(id, result: nil) }
    }
}
