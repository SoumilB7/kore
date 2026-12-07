import AgentTools
import Foundation
import HostClient
import KoreCore
import KoreTrust
import KoreUI
import LinkProtocol
import src

/// A service on this Mac (`ServiceGrant`), sending with `kore send --as <name>` through this
/// socket: a program that isn't a chat, with a pass of its own in a 0600 file beside the socket.
/// Only the owner makes one (2026-12-06): `kore allow <name> --service` shows the Allow card, and
/// Kore keeps the pass with this Mac's identity key's signature over what was allowed
/// (`ServiceApproval`); a file that doesn't check is ignored and logged. Welcomed only from a
/// process no chat's CLI runs and whose parents can be read, from its `--from` program if it has
/// one, while Arsenal's switch is on; it sends messages into this Mac's chats and does nothing
/// else. Its file decides at every command, so a `kore revoke` takes effect at the next one.
extension AgentChannel {
    /// This Mac's services: `services/` in the socket's folder (`kore` finds it beside the socket).
    static var serviceGrants: ServiceGrantStore { ServiceGrantStore(folder: directory.appendingPathComponent("services", isDirectory: true)) }

    static let serviceDeniedLine = "This service has no grant on this Mac: kore allow <name> --service (you Allow it on Kore's card), then send with --as <name>."
    static let serviceChatLine = "A chat sends with its own kore tools, never as a service."
    static let serviceOnlyLine = "A service sends messages only."
    static let serviceOffLine = "Arsenal is off on this Mac: services send only while it's on. Turn it on in Kore."
    static let serviceUnknownLine = "Kore can't tell which program this is (its parent processes can't be read): not sent."
    static let serviceBoxLine = "A Mac service sends into this Mac's chats only: for a box's chats, make it on the box (kore-host allow <name> --service)."
    static let serviceTooManyLine = "This Mac keeps \(ServiceLimits.most) services at most: revoke one first."

    /// This Mac's identity: its device id names the machine a service works on, and its key
    /// proves the approval key to a box (`ServiceWire.Answer.keyProof`). It never signs an
    /// approval. Tests set their own.
    static var serviceIdentity: @MainActor () async -> (device: UUID, signer: any IdentitySigner)? = {
        if let known = MacNet.shared?.identity { return known }
        if let net = KoreNetSwitch.shared, let env = net.env {
            let identities = net.identities
            return await Task.detached { (try? identities.get(env)).map { ($0.device, $0.signer) } }.value
        }
        return await Task.detached {
            let support = NodeMigration.standardRoot()
            return (try? MacIdentity.loadOrCreate(secrets: FileSecrets(folder: FileSecrets.folder(support: support)), defaults: .standard)).map { ($0.device, $0.signer) }
        }.value
    }

    /// This Mac's service-approval key (`EnclaveApprovalKey`): the one key that signs its
    /// approvals, each signature with Touch ID or the Mac's password. Nil when it can't be made or
    /// read (said in the log); approvals are refused then. Tests set their own.
    static var serviceApprover: @MainActor () async -> (any ServiceApprover)? = {
        if let kept = approverKept { return kept }
        let made: Result<any ServiceApprover, Error> = await Task.detached {
            do {
                let secrets = FileSecrets(folder: FileSecrets.folder(support: NodeMigration.standardRoot()))
                return .success(try EnclaveApprovalKey.loadOrCreate(secrets) as any ServiceApprover)
            } catch {
                return .failure(error)
            }
        }.value
        switch made {
        case .success(let key):
            approverKept = key
            return key
        case .failure(let error):
            UILog.event(.warn, "service-approval-key", ["reason": "\(error)"])
            return nil
        }
    }
    private static var approverKept: (any ServiceApprover)?

    /// The card, asked of the owner: Kore's queue of Allow cards (`DeviceAsks`). Tests set their own.
    static var serviceAsks: @MainActor () -> DeviceAsks = { MacNet.shared?.asks ?? fallbackAsks }
    private static let fallbackAsks = DeviceAsks()

    /// This Mac's id and approval key once read (each command checks the file against them
    /// without waiting).
    private(set) static var serviceSelf: (device: UUID, key: Data?)?
    static var serviceLimits = ServiceLimits()
    /// Files ignored and logged already, by name and modification time.
    private static var serviceIgnored: Set<String> = []
    /// Boxes' services' cards showing, by the box link and the ask's id.
    private static var boxCards: [String: DeviceAsks.Ask] = [:]

    /// This Mac as its services know it: its id, its identity key, its approval key.
    struct ServiceMe {
        let device: UUID
        let signer: any IdentitySigner
        let approver: (any ServiceApprover)?
    }

    /// Reads the identity and the approval key (once), for the checks that follow.
    static func serviceReady() async -> ServiceMe? {
        guard let me = await serviceIdentity() else { return nil }
        let approver = await serviceApprover()
        serviceSelf = (me.device, approver?.publicKey)
        return ServiceMe(device: me.device, signer: me.signer, approver: approver)
    }

    /// The owner at this Mac, said by the approval key: its signature needs Touch ID or the Mac's
    /// password (`EnclaveApprovalKey`), whoever asks. What it signs is thrown away, and is never an
    /// approval's digest (a fixed prefix and a fresh id). No key (no Secure Enclave): nobody, as
    /// approvals are refused then. Tests set `serviceApprover`.
    static func ownerHere(_ reason: String) async -> Bool {
        guard let approver = await serviceApprover() else { return false }
        let message = Data("kore-arsenal-device-presence:\(UUID().uuidString)".utf8)
        return (try? await Task.detached { try approver.sign(message, reason: reason) }.value) != nil
    }

    /// Signs an approval with the approval key, off the main actor (the system asks the owner).
    static func approve(_ approval: ServiceApproval, with approver: any ServiceApprover) async throws -> Data {
        let digest = approval.digest
        let reason = "allow the service \u{201C}\(approval.name)\u{201D}"
        return try await Task.detached { try approver.sign(digest, reason: reason) }.value
    }

    /// The key a device signs this Mac's services' approvals with: this Mac's approval key, or the
    /// fingerprint key of a phone in this Mac's book that this Mac's approval key vouched for (at
    /// the owner's Touch ID, `servicePhoneVouch`). Never an identity key; never a phone the book
    /// alone names (a file its user can write).
    static func serviceKey(_ device: UUID) -> Data? {
        guard let me = serviceSelf else { return nil }
        if me.device == device { return me.key }
        guard let record = serviceBook().first(where: { $0.id == device }), record.kind == .phone else { return nil }
        return ServiceApproval.key(of: record, vouchedBy: me.key)
    }

    /// This Mac's device book's records. Tests set their own.
    static var serviceBook: @MainActor () -> [DeviceRecord] = { (try? MacNet.shared?.host.book.read().devices) ?? [] }
    /// Writes a phone's vouch into the book: false when the phone is gone or its fingerprint key
    /// changed since. Tests set their own.
    static var serviceBookVouch: @MainActor (_ phone: UUID, _ raiseKey: Data, _ proof: Data) -> Bool = { phone, raise, proof in
        guard let net = MacNet.shared else { return false }
        var kept = false
        _ = try? net.host.book.update { devices in
            guard let at = devices.firstIndex(where: { $0.id == phone && $0.raiseKey == raise }) else { return }
            devices[at].approverProof = proof
            kept = true
        }
        if kept { net.phonesChanged() }
        return kept
    }

    /// The grant `name`'s file holds for `pass`, if its approval checks; a file that doesn't is
    /// logged once.
    static func serviceGrant(_ name: String, pass: String) -> ServiceGrant? {
        guard let me = serviceSelf else { return nil }
        switch ServicePasses.check(serviceGrants, name: name, pass: pass, machine: me.device, key: serviceKey) {
        case .sends(let grant): return grant
        case .none: return nil
        case .unapproved(let why):
            let file = serviceGrants.folder.appendingPathComponent(name + ".json")
            let stamp = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if serviceIgnored.insert("\(name):\(stamp)").inserted { UILog.event("service-ignored", ["service": name, "reason": why]) }
            return nil
        }
    }

    /// Where a caller stands, before anything it says counts: nil when it may go on as a service.
    func serviceRefusal(_ verdict: AgentCaller.Verdict, _ client: Client) -> String? {
        guard AgentGrants.enabled else { return Self.serviceOffLine }
        guard client.peer != nil else { return Self.serviceUnknownLine }
        guard case .external = verdict else { return Self.serviceChatLine }
        return nil
    }

    // MARK: Hello

    /// The hello of a service: its grant, from a process outside every chat.
    /// A hello counts nothing against a service: its sends do (`serviceCommand`). A hello without
    /// a good pass counts against the process that said it.
    func serviceHello(_ name: String, pass: String?, verdict: AgentCaller.Verdict, _ client: Client) {
        let caller = client.peer?.pid ?? 0
        if let free = Self.serviceLimits.blocked(caller, at: Date()) {
            return refuse(client, .rateLimited, "\(ServiceLimits.failuresPerMinute) failed tries a minute at most: " + Self.freesUp(free))
        }
        if let refusal = serviceRefusal(verdict, client) {
            if refusal != Self.serviceOffLine { Self.serviceLimits.failed(caller, at: Date()) }
            return refuse(client, .denied, refusal)
        }
        Task { @MainActor [weak self, weak client] in
            _ = await Self.serviceReady()
            guard let self, let client, AgentChannel.current === self else { return }
            guard let pass, let grant = Self.serviceGrant(name, pass: pass) else {
                Self.serviceLimits.failed(caller, at: Date())
                return self.refuse(client, .denied, Self.serviceDeniedLine)
            }
            if let from = grant.from, !ServiceCaller.here.runs(from, pid: caller) {
                Self.serviceLimits.failed(caller, at: Date())
                return self.refuse(client, .denied, "This service sends only from \(from).")
            }
            client.service = name
            client.servicePass = pass
            client.named = true
            self.log("agent-hello", client, ["caller": "service", "service": name])
            self.send(client, AgentWelcome(caller: AgentCallerInfo(class: "service", title: name), tier: .watch, commands: [AgentCommand.send.name]))
        }
    }

    /// A service's command: `chat.send`, under its grant as its file says now.
    func serviceCommand(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) {
        guard let service = client.service else { return }
        var target: String?
        // Revoked, made again with a new pass, or Arsenal turned off since its hello.
        let revoked = Self.serviceGrant(service, pass: client.servicePass) == nil
        if !AgentGrants.enabled {
            fail(client, id, .denied, Self.serviceOffLine)
        } else if revoked {
            fail(client, id, .denied, Self.serviceDeniedLine)
        } else if name != AgentCommand.send.name {
            fail(client, id, .denied, Self.serviceOnlyLine)
        } else if let free = Self.serviceLimits.attempt(service, at: Date()) {
            fail(client, id, .limit, "\(ServiceLimits.perMinute) messages a minute at most a service, \(ServiceLimits.machinePerMinute) for all: " + Self.freesUp(free))
        } else {
            target = serviceSend(args, client, id)
        }
        let known = Self.commands.contains { $0.name == name } ? name : "unknown"
        log("agent-cmd", client, ["caller": "service", "service": service, "cmd": known, "target": target, "result": lastResult])
        // Revoked: its connection ends too.
        if revoked || !AgentGrants.enabled { refuse(client, .denied, revoked ? Self.serviceDeniedLine : Self.serviceOffLine) }
    }

    /// The message, to an open chat of this Mac named by its id or its CLI session's (never a
    /// title), in any window; a chat that isn't open, from `folder`'s History, opened as History
    /// opens it. Never a box's chat: a box's services are the box's.
    private func serviceSend(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let service = client.service, let grant = Self.serviceGrant(service, pass: client.servicePass) else { return nil }
        guard let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        if let refusal = Chat.arsenalRefusal(text) {
            fail(client, id, .refused, refusal.message)
            return nil
        }
        if MessageSender.serviceLed(text) {
            fail(client, id, .refused, Chat.serviceLedRefusal.message)
            return nil
        }
        guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its id.")
            return nil
        }
        let said = MessageSender.serviceText(service, text)
        let found = Self.serviceOpenChats(ref)
        if found.count > 1 {
            fail(client, id, .ambiguous, "Several chats have that id: give more of it.")
            return nil
        }
        if let chat = found.first {
            guard !chat.services.onBox else {
                fail(client, id, .denied, Self.serviceBoxLine)
                return chat.id.uuidString
            }
            guard grant.reaches([chat.listedId, chat.sessionId]) else {
                fail(client, id, .denied, "This service sends only to \(grant.toLine).")
                return chat.id.uuidString
            }
            delivered(chat, said, lead: "", spend: false, named: false, reportTo: nil, when: Self.when(args), client, id)
            return chat.id.uuidString
        }
        let wanted = ref.lowercased()
        guard wanted.count >= 8, wanted.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            fail(client, id, .noChat, "A service names a chat by its id, never a title.")
            return nil
        }
        guard let folder = args.folder else {
            fail(client, id, .noChat, "No open chat has the id \u{201C}\(ref.prefix(40))\u{201D}: to open it from History, give its folder (--folder).")
            return nil
        }
        guard let window = Self.serviceWindow(folder) else {
            fail(client, id, .noWindow, "No Kore window has that folder open.")
            return nil
        }
        guard window.boxFolder == nil else {
            fail(client, id, .denied, Self.serviceBoxLine)
            return nil
        }
        if let free = Self.serviceLimits.open(service, at: Date()) {
            fail(client, id, .limit, "\(ServiceLimits.opensPerMinute) chats opened a minute at most a service: " + Self.freesUp(free))
            return nil
        }
        let pass = client.servicePass
        Task { @MainActor [weak self, weak client] in
            var past = await window.arsenalPast(fresh: false)
            if !past.contains(where: { ShortID.names(wanted, $0.id.lowercased()) }) { past = await window.arsenalPast(fresh: true) }
            guard let self, let client, AgentChannel.current === self else { return }
            let matches = past.filter { ShortID.names(wanted, $0.id.lowercased()) && !$0.archived }
            guard matches.count == 1, let summary = matches.first else {
                return self.fail(client, id, matches.isEmpty ? .noChat : .ambiguous, matches.isEmpty ? "No past chat in that folder has that id." : "Several past chats match that id: give more of it.")
            }
            // Revoked while History was read: nothing opens.
            guard let grant = Self.serviceGrant(service, pass: pass), AgentGrants.enabled else { return self.fail(client, id, .denied, Self.serviceDeniedLine) }
            guard grant.reaches([summary.id]) else { return self.fail(client, id, .denied, "This service sends only to \(grant.toLine).") }
            switch await window.arsenalOpen(session: summary.id, under: nil, quiet: true) {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                // And again once it's open: a revoke meanwhile sends nothing.
                guard Self.serviceGrant(service, pass: pass) != nil, AgentGrants.enabled else { return self.fail(client, id, .denied, Self.serviceDeniedLine) }
                let lead = opened ? "Opened \u{201C}\(AgentReads.title(chat.title))\u{201D}. " : ""
                self.delivered(chat, said, lead: lead, spend: false, opened: opened, reportTo: nil, when: Self.when(args), client, id)
            }
        }
        return nil
    }

    /// The open chats `ref` names: by Kore's id (or its short form), else by its CLI session's id.
    static func serviceOpenChats(_ ref: String) -> [Chat] {
        let open = Array(AgentReads.chatsByID().values)
        let wanted = ref.lowercased()
        var found = open.filter { ShortID.names(wanted, $0.id.uuidString.lowercased()) }
        if found.isEmpty, wanted.count >= 8 { found = open.filter { $0.listedId.map { ShortID.names(wanted, $0.lowercased()) } ?? false } }
        return found
    }

    /// The open window a service's `--folder` names: its path (`~` for the home), or a box's
    /// folder as `kore ls` shows it (`devbox:~/app`).
    static func serviceWindow(_ folder: String) -> Workspace? {
        let path = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).standardizedFileURL.path
        for window in AgentReads.workspaces() {
            let listed: String = window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path)
            if listed == folder { return window }
            if window.boxFolder == nil, window.folder.standardizedFileURL.path == path { return window }
        }
        return nil
    }
}

// MARK: Allowing one

/// `kore allow` once allowed: its line.
struct AgentServiceAllowed: Encodable, Sendable {
    var type = "allowed"
    let message: String
}

extension AgentChannel {
    /// `kore allow <name> --service …`: from a process outside every chat, `--to` resolved to one
    /// of this Mac's chats, the owner asked on the card; once allowed, the pass is kept with this
    /// Mac's signature, and the caller told.
    func serviceAllowHello(_ request: ServiceRequest, verdict: AgentCaller.Verdict, _ client: Client) {
        if let refusal = serviceRefusal(verdict, client) { return refuse(client, .denied, refusal == Self.serviceChatLine ? ServiceCommands.inChatLine : refusal) }
        var request = request
        guard ServiceGrant.validName(request.name) else { return refuse(client, .invalid, ServiceGrantError.badName.description) }
        if let from = request.from {
            guard ServiceGrant.validFrom(from), from.hasPrefix("/") else { return refuse(client, .invalid, "--from takes the program's full path on a Mac.") }
            guard let resolved = ServiceCaller.resolved(from) else { return refuse(client, .invalid, "No program at \(from) on this Mac.") }
            if let why = ServiceCaller.refusal(resolved) { return refuse(client, .invalid, why) }
            request.from = resolved
        }
        let store = Self.serviceGrants
        let replaces = store.names().contains(request.name)
        guard replaces || store.count < ServiceLimits.most else { return refuse(client, .invalid, Self.serviceTooManyLine) }
        var to: (id: String, title: String)?
        if let ref = request.to {
            guard ServiceGrant.validTo(ref) else { return refuse(client, .invalid, ServiceGrantError.badChat.description) }
            let found = Self.serviceOpenChats(ref)
            guard found.count == 1, let chat = found.first else {
                return refuse(client, .noChat, found.isEmpty ? "--to names a chat open in Kore now: open it, then try again." : "Several chats have that id: give more of it.")
            }
            guard !chat.services.onBox else { return refuse(client, .denied, Self.serviceBoxLine) }
            // Its CLI session's id: the one that stays the same across Kore's launches.
            guard let session = chat.listedId ?? chat.sessionId else {
                return refuse(client, .noChat, "That chat has no session yet: send it a message first, then try again.")
            }
            to = (session.lowercased(), AgentReads.title(chat.title))
        }
        Task { @MainActor [weak self, weak client] in
            guard let me = await Self.serviceReady(), me.approver != nil || !Self.servicePhones().isEmpty else {
                guard let self, let client else { return }
                return self.refuse(client, .denied, "This Mac's approval key couldn't be made or read (it needs the Secure Enclave and Touch ID or a password): nothing was allowed.")
            }
            guard let self, AgentChannel.current === self, client != nil else { return }
            let asked = ServicePasses.asked(request, to: to?.id, machine: me.device, now: Date())
            Self.serviceAskOwner(asked.approval, toTitle: to?.title, replaces: replaces, me: me) { [weak self, weak client] decision in
                guard let self, let client else { return }
                let approval: ServiceApproval, signature: Data, on: String?
                switch decision {
                case .refused(let line, let reason):
                    UILog.event("service-denied", ["service": request.name, "reason": reason])
                    return self.refuse(client, .denied, line)
                case .allowed(let by, let signed, let phone):
                    var allowed = asked.approval
                    allowed.by = by
                    (approval, signature, on) = (allowed, signed, phone)
                }
                do {
                    try Self.serviceGrants.save(ServiceGrant(approval, pass: asked.pass, toTitle: to?.title, signature: signature))
                } catch {
                    return self.refuse(client, .denied, "The pass couldn't be kept: \(error).")
                }
                UILog.event(
                    "service-allowed", ["service": request.name, "to": to?.id, "from": request.from, "replaced": replaces ? "1" : nil, "on": on == nil ? nil : "phone"])
                AgentGrants.servicesChanged()
                let grant = ServiceGrant(approval, pass: asked.pass, toTitle: to?.title, signature: Data())
                let line = "allowed service \(request.name) on this Mac\(on.map { " (on \($0))" } ?? ""): sends to \(grant.toLine)" + (request.from.map { " from \($0)" } ?? "")
                    + (replaces ? " (a new pass: the old one no longer sends)" : "")
                self.clients[client.token] = nil
                client.finish(after: Self.encode(AgentServiceAllowed(message: line)))
            }
        }
    }

    // MARK: Asked on this Mac's card and on the owner's phones

    /// A phone of the owner's linked to this Mac now, that can sign a service's approval with
    /// its fingerprint key (in this Mac's book).
    package struct ServicePhone {
        package let device: UUID
        package let name: String
        package let key: Data
        package let tell: @MainActor (Data) -> Void
        package init(device: UUID, name: String, key: Data, tell: @escaping @MainActor (Data) -> Void) {
            (self.device, self.name, self.key, self.tell) = (device, name, key, tell)
        }
    }

    /// The owner's phones linked now (their own, untagged; online; with a fingerprint key this
    /// Mac's approval key vouched for). Tests set their own.
    static var servicePhones: @MainActor () -> [ServicePhone] = {
        guard let net = MacNet.shared else { return [] }
        return net.phones.values.compactMap { link in
            guard !link.ended, !link.parked, link.record.tags.isEmpty, let key = serviceKey(link.id) else { return nil }
            return ServicePhone(device: link.id, name: link.record.name, key: key) { [weak link] data in link?.tell(data) }
        }
    }

    // MARK: Phones that may allow this Mac's services

    /// The owner's phones linked now that could allow services once vouched for: untagged, added
    /// by a Mac, with a fingerprint key, not paused, and not vouched for by this Mac's approval
    /// key yet. Tests set their own.
    static var serviceUnvouched: @MainActor () -> [DeviceRecord] = {
        guard let net = MacNet.shared else { return [] }
        let book = serviceBook()
        return net.phones.values.compactMap { link -> DeviceRecord? in
            guard !link.ended, link.record.tags.isEmpty, let record = book.first(where: { $0.id == link.id }) else { return nil }
            return record
        }.filter { ServiceApproval.key(of: $0) != nil && serviceKey($0.id) == nil }
    }

    /// Phones asked about this launch, by id and fingerprint key: each is asked once.
    private static var vouchAsked: Set<String> = []

    /// A phone of the owner's lets this Mac's services be allowed on it only once this Mac's
    /// approval key signed its id and fingerprint key, at the owner's Touch ID (the owner,
    /// 2026-12-06: "Touch ID on each Allow"). Asked on a card, once a launch per phone, while this
    /// Mac has services or is asking for one: never for an owner who doesn't use them.
    static func servicePhoneVouch(force: Bool = false) {
        guard AgentGrants.enabled, force || serviceGrants.count > 0 || !macAsks.isEmpty else { return }
        // Which phones are vouched for needs this Mac's approval key read first.
        guard serviceSelf != nil else {
            Task { @MainActor in if await serviceReady() != nil { servicePhoneVouch(force: force) } }
            return
        }
        for record in serviceUnvouched() {
            guard let raise = record.raiseKey, vouchAsked.insert("\(record.id):\(ServiceApproval.keyPrint(raise))").inserted else { continue }
            var info = DeviceCardInfo(
                title: "Let \(record.name) allow services?",
                note: "Then a service's Allow card shows on \(record.name) too, and its fingerprint allows it while you're away. Touch ID confirms this here.",
                node: "", address: "", login: "", firstSeen: record.added, kind: .phone, name: record.name)
            info.facts = [.init("Fingerprint key", ServiceApproval.keyPrint(raise), mono: true)]
            _ = serviceAsks().ask(info) { answer in
                guard answer == .allow else {
                    UILog.event("service-phone", ["device": record.id.uuidString.lowercased(), "vouched": "0", "reason": answer == .timeout ? "timeout" : nil])
                    return
                }
                Task { @MainActor in
                    guard let approver = await serviceApprover() else { return UILog.event(.warn, "service-phone", ["reason": "no approval key"]) }
                    let digest = ServiceApproval.phoneDigest(phone: record.id, raiseKey: raise)
                    let reason = "let \(record.name) allow services"
                    guard let proof = try? await Task.detached(operation: { try approver.sign(digest, reason: reason) }).value else {
                        return UILog.event("service-phone", ["device": record.id.uuidString.lowercased(), "vouched": "0", "reason": "presence"])
                    }
                    let kept = serviceBookVouch(record.id, raise, proof)
                    UILog.event("service-phone", ["device": record.id.uuidString.lowercased(), "vouched": kept ? "1" : "0", "reason": kept ? nil : "changed"])
                }
            }
        }
    }

    /// How a Mac service's ask ended: allowed (by this Mac, or on the phone named), or not, said
    /// in one line.
    enum ServiceDecision {
        case allowed(by: UUID, signature: Data, phone: String?)
        case refused(String, reason: String?)
    }

    /// A Mac service waiting for the owner: its card here and the phones asked, by the ask's id.
    final class MacServiceAsk {
        let approval: ServiceApproval
        let phones: [UUID: ServicePhone]
        let done: @MainActor (ServiceDecision) -> Void
        var card: DeviceAsks.Ask?
        init(approval: ServiceApproval, phones: [UUID: ServicePhone], done: @escaping @MainActor (ServiceDecision) -> Void) {
            (self.approval, self.phones, self.done) = (approval, phones, done)
        }
    }

    private static var macAsks: [String: MacServiceAsk] = [:]
    private static var macAskSerial = 0

    /// Asks the owner for `approval`: the card on this Mac and, so a service can be allowed while
    /// away, the same ask on each owner phone linked now. The first answer wins (this Mac's
    /// signature, or a phone's with its fingerprint key); the rest close.
    static func serviceAskOwner(
        _ approval: ServiceApproval, toTitle: String?, replaces: Bool, me: ServiceMe,
        done: @escaping @MainActor (ServiceDecision) -> Void
    ) {
        macAskSerial += 1
        let id = "m\(macAskSerial)"
        let phones = servicePhones()
        let pending = MacServiceAsk(approval: approval, phones: Dictionary(phones.map { ($0.device, $0) }) { first, _ in first }, done: done)
        macAsks[id] = pending
        // Phones not vouched for yet: asked about once, for the next service.
        servicePhoneVouch(force: true)
        // The phones first: a card answered at once (a test's) closes them again.
        if !phones.isEmpty {
            let ask = BoxTools.encode(ServiceWire.Ask(id: id, approval: approval, toTitle: toTitle, machineName: Host.current().localizedName ?? "Mac", replaces: replaces))
            for phone in phones { phone.tell(ask) }
            UILog.event("service-asked", ["service": approval.name, "phones": "\(phones.count)"])
        }
        let info = serviceCard(approval, toTitle: toTitle, machine: "this Mac", replaces: replaces, kind: .mac)
        let card = serviceAsks().ask(info) { answer in
            switch answer {
            case .gone:
                // Closed by a phone's answer, decided already.
                return
            case .allow:
                var signed = approval
                signed.by = me.device
                guard let approver = me.approver else { return decide(id, .refused("This Mac has no approval key: nothing was allowed.", reason: "key")) }
                // Then Touch ID (or the Mac's password): the key signs only with the owner there.
                Task { @MainActor in
                    do {
                        decide(id, .allowed(by: me.device, signature: try await approve(signed, with: approver), phone: nil))
                    } catch {
                        decide(id, .refused("Not allowed: Touch ID or the password wasn't given.", reason: "presence"))
                    }
                }
            case .deny:
                decide(id, .refused("Not allowed on this Mac.", reason: nil))
            case .timeout:
                decide(id, .refused("No answer on the card in time: nothing was allowed.", reason: "timeout"))
            }
        }
        if macAsks[id] != nil { pending.card = card }
    }

    /// A phone's answer: only from a phone asked, a Deny ends it, an Allow counts only when the
    /// phone signed it, as itself, with the fingerprint key this Mac holds for it.
    static func servicePhoneAnswered(_ device: UUID, _ answer: ServiceWire.Answer) {
        guard let pending = macAsks[answer.id], let phone = pending.phones[device] else { return }
        guard let by = answer.by, let signature = answer.signature.flatMap({ Data(base64Encoded: $0) }) else {
            return decide(answer.id, .refused("Not allowed on \(phone.name).", reason: "phone"))
        }
        var approval = pending.approval
        approval.by = by
        guard by == device, approval.verify(signature, key: phone.key) else {
            return decide(answer.id, .refused("\(phone.name)'s answer didn't check: nothing was allowed.", reason: "signature"))
        }
        decide(answer.id, .allowed(by: by, signature: signature, phone: phone.name))
    }

    /// The ask's end, once: the phones still showing its card hear it's over, the card here closes.
    private static func decide(_ id: String, _ decision: ServiceDecision) {
        guard let pending = macAsks.removeValue(forKey: id) else { return }
        let over = BoxTools.encode(ServiceWire.Answer(id: id, by: nil, signature: nil))
        for phone in pending.phones.values { phone.tell(over) }
        if let card = pending.card { serviceAsks().cancel(card) }
        pending.done(decision)
    }

    /// The Allow card for a service: what it sends into, from what, on which machine.
    static func serviceCard(_ approval: ServiceApproval, toTitle: String?, machine: String, replaces: Bool, kind: DeviceRow.Kind) -> DeviceCardInfo {
        var info = DeviceCardInfo(
            title: "Allow service \(approval.name)?", note: ServicePasses.cardNote(approval, toTitle: toTitle, machineName: machine, replaces: replaces), node: "", address: "",
            login: "", firstSeen: Date(), kind: kind, name: approval.name)
        info.facts = [
            .init("Sends to", approval.to.map { id in toTitle.map { "\u{201C}\($0)\u{201D}" } ?? ShortID.of(id) } ?? "Any chat"),
            .init("From", approval.from ?? ServicePasses.anyProgramLine, mono: approval.from != nil),
            .init("On", machine),
        ] + (replaces ? [.init("Replaces", "The service of that name")] : [])
        return info
    }

    // MARK: A box's services

    /// A box's service asking the owner (`ServiceWire.Ask`): its card here; allowed, this Mac signs
    /// what the box asked, only for that box (its device id as this Mac knows it), with the key
    /// that box holds for this Mac.
    static func installServiceCards() {
        ArsenalServices.list = {
            if serviceSelf == nil { Task { _ = await serviceReady() } }
            let store = serviceGrants
            return store.names().map { name in
                guard let grant = store.load(name) else { return ArsenalServices.Row(name: name, to: "—", from: nil, allowed: false, created: 0) }
                let allowed = serviceSelf.map { ServicePasses.unapproved(grant, machine: $0.device, key: serviceKey) == nil }
                return ArsenalServices.Row(name: name, to: grant.toLine, from: grant.from, allowed: allowed, created: grant.created)
            }
        }
        ArsenalServices.revoke = { name in
            ArsenalServices.forget(name)
            guard serviceGrants.revoke(name) else { return }
            UILog.event("service-revoked", ["service": name])
            // Its connection, if one is open, ends at its next command (the file decides).
            AgentGrants.servicesChanged()
        }
        HostConnection.serviceAsked = { connection, ask in
            let cardKey = "\(ObjectIdentifier(connection).hashValue):\(ask.id)"
            guard let box = connection.boxDevice, ask.approval.machine == box else {
                UILog.event("service-refused", ["service": ask.approval.name, "reason": "machine"])
                return connection.serviceAnswer(.init(id: ask.id, by: nil, signature: nil))
            }
            let name = NodeNames.name(connection.alias)
            var info = serviceCard(ask.approval, toTitle: ask.toTitle, machine: name, replaces: ask.replaces, kind: .box)
            // The box holds no approval key for this Mac (its first service, or forgotten there).
            if ask.learns == true {
                info.facts?.append(.init("New to \(name)", "It learns this Mac's approval key" + (serviceSelf?.key.map { " \(ServiceApproval.keyPrint($0))" } ?? "")))
            }
            boxCards[cardKey] = serviceAsks().ask(info) { [weak connection] answer in
                boxCards[cardKey] = nil
                guard let connection else { return }
                guard answer == .allow else {
                    if answer != .gone { connection.serviceAnswer(.init(id: ask.id, by: nil, signature: nil)) }
                    return
                }
                Task { @MainActor in
                    guard let me = await serviceReady(), me.device != box, let approver = me.approver else {
                        return connection.serviceAnswer(.init(id: ask.id, by: nil, signature: nil))
                    }
                    var approval = ask.approval
                    approval.by = me.device
                    // The approval with the approval key (Touch ID); the key itself vouched for by the
                    // identity key that box holds for this Mac, for a box that doesn't know it yet.
                    let identity = (me.signer as? any PeerSigner)?.signer(for: box) ?? me.signer
                    guard let signature = try? await approve(approval, with: approver),
                        let proof = try? identity.sign(ServiceApproval.keyDigest(device: me.device, key: approver.publicKey))
                    else { return connection.serviceAnswer(.init(id: ask.id, by: nil, signature: nil)) }
                    UILog.event("service-allowed", ["service": approval.name, "box": name])
                    connection.serviceAnswer(.init(id: ask.id, by: me.device, signature: signature, approvalKey: approver.publicKey, keyProof: proof))
                }
            }
        }
        PhoneLink.serviceAnswered = { device, answer in servicePhoneAnswered(device, answer) }
        MacNet.servicePhonesChanged = { servicePhoneVouch() }
        HostConnection.serviceAskOver = { connection, id in
            if let card = boxCards.removeValue(forKey: "\(ObjectIdentifier(connection).hashValue):\(id)") { serviceAsks().cancel(card) }
        }
    }
}
