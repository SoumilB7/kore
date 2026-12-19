import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
package final class HostLoginMoves {
    private let accounts: HostAccounts
    private let file: URL
    private let codexHome: URL
    var chatsOn: (String) -> Int = { _ in 0 }
    var codexChats: () -> Int = { 0 }
    var codexSignedIn: () async -> Bool = {
        guard let ops = Registry.provider("codex")?.account, let reply = try? await ops.calls.status() else { return false }
        if case .signedIn = ops.parse(reply) { return true }
        return false
    }
    nonisolated package static let codexKey = "codex:main"
    nonisolated static let pauseLife: TimeInterval = 10 * 60
    var now: () -> Date = Date.init
    private struct Saved: Codable, Sendable {
        var paused: [String: String] = [:]
        var pausedAt: [String: Double]?

        func live(_ login: String, at now: Date) -> Bool {
            guard paused[login] != nil, let at = pausedAt?[login] else { return false }
            return now.timeIntervalSince1970 - at < HostLoginMoves.pauseLife
        }
    }

    private var saved: Saved

    package init(accounts: HostAccounts, state: URL, codexHome: URL) {
        self.accounts = accounts
        self.codexHome = codexHome
        file = state.appendingPathComponent("login-moves.json")
        saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    package func paused(_ login: String) -> Bool {
        lapse()
        return saved.paused[login] != nil
    }

    nonisolated package static func isPaused(_ login: String, state: URL) -> Bool {
        guard let data = try? Data(contentsOf: state.appendingPathComponent("login-moves.json")),
            let saved = try? JSONDecoder().decode(Saved.self, from: data)
        else { return false }
        return saved.live(login, at: Date())
    }

    private func lapse() {
        let at = now()
        let gone = saved.paused.keys.filter { !saved.live($0, at: at) }
        guard !gone.isEmpty else { return }
        for login in gone {
            HostJournal.note("login export", ["move": saved.paused[login], "login": login, "outcome": "lapsed"])
            saved.paused[login] = nil
            saved.pausedAt?[login] = nil
        }
        save()
    }

    private func pause(_ login: String, _ moveId: String) {
        saved.paused[login] = moveId
        saved.pausedAt = (saved.pausedAt ?? [:]).merging([login: now().timeIntervalSince1970]) { $1 }
        save()
    }

    private func unpause(_ login: String) {
        saved.paused[login] = nil
        saved.pausedAt?[login] = nil
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        do { try HostPaths.privateFile(data, to: file) } catch { HostJournal.writeFailed(file, HostJournal.code(error)) }
    }

    package struct From: Codable, Equatable, Sendable {
        package var host: String?
        package var moveId: String
        package var used: Bool?
    }

    nonisolated static func markUsed(_ dir: URL) {
        guard var from = from(dir), from.used != true else { return }
        from.used = true
        if let data = try? JSONEncoder().encode(from) { try? LoginVault.writePrivate(data, to: dir.appendingPathComponent(fromFile)) }
    }

    nonisolated static let fromFile = ".kore-from"

    private func staging(_ moveId: String) -> URL { accounts.root.appendingPathComponent(".incoming-\(moveId)", isDirectory: true) }

    private func credentials(_ login: String) -> URL? {
        if login == LinkAccount.main { return accounts.main.appendingPathComponent(".credentials.json") }
        return accounts.folder(login)?.appendingPathComponent(".credentials.json")
    }

    package func importPrepare(_ args: ControlArgs, id: String) -> LoginMoveResult {
        if args.provider == "codex" { return codexImportPrepare(args, id: id) }
        guard args.provider == "claude" else { return .refused(id, .invalid, "That CLI's logins don't move here.") }
        guard let moveId = args.moveId, let data = args.data.flatMap({ Data(base64Encoded: $0) }), let sha = args.sha else {
            return .refused(id, .invalid, "Name the move and send the login.")
        }
        if args.force != true, let held = sameSignIn(data) { return .refused(id, .invalid, "This login is already on this box as “\(held)”.") }
        let dir = staging(moveId)
        let creds = dir.appendingPathComponent(".credentials.json")
        do {
            try HostPaths.privateFolder(dir)
            try LoginVault.writePrivate(data, to: creds)
            if let text = args.text { try LoginVault.writePrivate(Data(text.utf8), to: dir.appendingPathComponent(".claude.json")) }
            let from = From(host: args.host, moveId: moveId)
            try LoginVault.writePrivate(try JSONEncoder().encode(from), to: dir.appendingPathComponent(Self.fromFile))
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return .refused(id, .invalid, "Couldn't write the login here.")
        }
        guard let written = try? Data(contentsOf: creds), LoginMove.sha(written) == sha else {
            try? FileManager.default.removeItem(at: dir)
            HostJournal.note("login import", ["move": moveId, "outcome": "sha"])
            return .refused(id, .invalid, "sentWrong")
        }
        // Never run the CLI on a staged login: `auth status` online refreshes or wipes tokens the source still holds.
        guard LoginCredential.complete(written, cli: "claude") else {
            try? FileManager.default.removeItem(at: dir)
            HostJournal.note("login import", ["move": moveId, "outcome": "notALogin"])
            return .refused(id, .invalid, "notALogin")
        }
        HostJournal.note("login import", ["move": moveId, "outcome": "staged"])
        return LoginMoveResult(id: id, ok: true)
    }

    package func importCommit(_ args: ControlArgs, id: String) async -> LoginMoveResult {
        if args.provider == "codex" { return await codexImportCommit(args, id: id) }
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        let dir = staging(moveId)
        if !FileManager.default.fileExists(atPath: dir.path) {
            if let placed = placed(moveId) { return LoginMoveResult(id: id, ok: true, login: placed) }
            return .refused(id, .invalid, "No such move here.")
        }
        if args.force == true, let login = args.login, let url = credentials(login), FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(".credentials.json")) else {
                return .refused(id, .invalid, "Couldn't read the staged login.")
            }
            do { try LoginVault.writePrivate(data, to: url) } catch { return .refused(id, .invalid, "Couldn't replace the login.") }
            try? FileManager.default.removeItem(at: dir)
            accounts.forget()
            HostJournal.note("login import", ["move": moveId, "outcome": "replaced", "login": login])
            let signedIn = await accounts.signedIn(folder: url.deletingLastPathComponent())
            return LoginMoveResult(id: id, ok: true, login: login, signedIn: signedIn)
        }
        let name = freeName(args.login ?? "moved")
        let placedDir = accounts.root.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.moveItem(at: dir, to: placedDir)
        } catch {
            return .refused(id, .invalid, "Couldn't put the login in place.")
        }
        accounts.forget()
        HostJournal.note("login import", ["move": moveId, "outcome": "placed", "login": name])
        let signedIn = await accounts.signedIn(folder: placedDir)
        HostJournal.note("login import", ["move": moveId, "outcome": signedIn ? "signedIn" : "signedOut"])
        return LoginMoveResult(id: id, ok: true, login: name, signedIn: signedIn)
    }

    package func importAbort(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        if args.provider == "codex" {
            if codexPlaced(moveId) { return LoginMoveResult(id: id, ok: true) }
            try? FileManager.default.removeItem(at: codexStaging(moveId))
            HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": "aborted"])
            return LoginMoveResult(id: id, ok: true)
        }
        if placed(moveId) != nil { return LoginMoveResult(id: id, ok: true) }
        try? FileManager.default.removeItem(at: staging(moveId))
        HostJournal.note("login import", ["move": moveId, "outcome": "aborted"])
        return LoginMoveResult(id: id, ok: true)
    }

    private func placed(_ moveId: String) -> String? {
        for login in accounts.ids() where login != LinkAccount.main {
            guard let dir = accounts.folder(login), let from = Self.from(dir) else { continue }
            if from.moveId == moveId { return login }
        }
        return nil
    }

    private func freeName(_ name: String) -> String {
        let taken = Set(accounts.ids()) .union(((try? FileManager.default.contentsOfDirectory(atPath: accounts.root.path)) ?? []))
        guard taken.contains(name) || name == LinkAccount.main else { return name }
        var n = 2
        while taken.contains("\(name)-\(n)") { n += 1 }
        return "\(name)-\(n)"
    }

    nonisolated package static func from(_ dir: URL) -> From? {
        (try? Data(contentsOf: dir.appendingPathComponent(fromFile))).flatMap { try? JSONDecoder().decode(From.self, from: $0) }
    }

    private func sameSignIn(_ data: Data) -> String? {
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        guard let incoming = LoginFingerprint.of(data, cli: "claude", key: key) else { return nil }
        for login in accounts.ids() {
            guard let url = credentials(login), let held = try? Data(contentsOf: url) else { continue }
            if LoginFingerprint.of(held, cli: "claude", key: key) == incoming { return login }
        }
        return nil
    }

    package func exportPrepare(_ args: ControlArgs, id: String) -> LoginMoveResult {
        if args.provider == "codex" { return codexExportPrepare(args, id: id) }
        guard args.provider == "claude" else { return .refused(id, .invalid, "That CLI's logins don't move here.") }
        guard let moveId = args.moveId, let login = args.login, accounts.exists(login), let url = credentials(login) else {
            return .refused(id, .goneLogin, "That login isn't on this box.")
        }
        lapse()
        if let other = saved.paused[login], other != moveId { return .refused(id, .invalid, "busy") }
        let running = chatsOn(login)
        guard running == 0 else { return .refused(id, .invalid, "inUse:\(running)") }
        pause(login, moveId)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            unpause(login)
            return .refused(id, .goneLogin, "notThere")
        }
        HostJournal.note("login export", ["move": moveId, "login": login, "outcome": "paused"])
        return LoginMoveResult(id: id, ok: true, data: data.base64EncodedString(), sha: LoginMove.sha(data))
    }

    package func exportCommit(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        lapse()
        guard let login = saved.paused.first(where: { $0.value == moveId })?.key else {
            return LoginMoveResult(id: id, ok: true)
        }
        if login == Self.codexKey {
            try? FileManager.default.removeItem(at: codexHome.appendingPathComponent("auth.json"))
            try? FileManager.default.removeItem(at: codexHome.appendingPathComponent(Self.fromFile))
        } else if login == LinkAccount.main {
            try? FileManager.default.removeItem(at: accounts.main.appendingPathComponent(".credentials.json"))
        } else if let dir = accounts.folder(login) {
            try? FileManager.default.removeItem(at: dir)
        }
        unpause(login)
        accounts.forget()
        HostJournal.note("login export", ["move": moveId, "login": login, "outcome": "deleted"])
        return LoginMoveResult(id: id, ok: true)
    }

    package func exportAbort(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        if let login = saved.paused.first(where: { $0.value == moveId })?.key {
            unpause(login)
            HostJournal.note("login export", ["move": moveId, "login": login, "outcome": "kept"])
        }
        return LoginMoveResult(id: id, ok: true)
    }

    package func fingerprints(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let key = args.key.flatMap({ Data(base64Encoded: $0) }) else { return .refused(id, .invalid, "Send the key.") }
        if args.provider == "codex" {
            let prints = [codexAuth].compactMap { url -> LoginPrint? in
                guard let data = try? Data(contentsOf: url), let print = LoginFingerprint.of(data, cli: "codex", key: key) else { return nil }
                return LoginPrint(cli: "codex", login: LinkAccount.main, email: nil, fingerprint: print, account: LoginIdentity.of(data, cli: "codex").account)
            }
            return LoginMoveResult(id: id, ok: true, prints: prints)
        }
        guard args.provider == "claude" else { return LoginMoveResult(id: id, ok: true, prints: []) }
        let emails = Dictionary(accounts.lastListed.map { ($0.id, $0.email) }, uniquingKeysWith: { a, _ in a })
        let prints = accounts.ids().compactMap { login -> LoginPrint? in
            guard let url = credentials(login), let data = try? Data(contentsOf: url),
                let print = LoginFingerprint.of(data, cli: "claude", key: key)
            else { return nil }
            let who = accountFile(login).flatMap { try? Data(contentsOf: $0) }.map { LoginIdentity.of($0, cli: "claude") }
            return LoginPrint(cli: "claude", login: login, email: (emails[login] ?? nil) ?? who?.email, fingerprint: print, account: who?.account)
        }
        return LoginMoveResult(id: id, ok: true, prints: prints)
    }

    private func accountFile(_ login: String) -> URL? {
        if login != LinkAccount.main { return accounts.folder(login)?.appendingPathComponent(".claude.json") }
        let inside = accounts.main.appendingPathComponent(".claude.json")
        if FileManager.default.fileExists(atPath: inside.path) || accounts.main.lastPathComponent != ".claude" { return inside }
        return accounts.main.deletingLastPathComponent().appendingPathComponent(".claude.json")
    }

    private var codexAuth: URL { codexHome.appendingPathComponent("auth.json") }
    private func codexStaging(_ moveId: String) -> URL { codexHome.appendingPathComponent(".incoming-\(moveId)", isDirectory: true) }

    private func codexPlaced(_ moveId: String) -> Bool { Self.from(codexHome)?.moveId == moveId }

    private var codexHeld: Data? {
        guard let data = try? Data(contentsOf: codexAuth), LoginCredential.complete(data, cli: "codex") else { return nil }
        return data
    }

    private func codexImportPrepare(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let moveId = args.moveId, let data = args.data.flatMap({ Data(base64Encoded: $0) }), let sha = args.sha else {
            return .refused(id, .invalid, "Name the move and send the login.")
        }
        if args.force != true, let held = codexHeld {
            let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let same = LoginFingerprint.of(held, cli: "codex", key: key) == LoginFingerprint.of(data, cli: "codex", key: key)
            return .refused(id, .invalid, same ? "This login is already on this box." : "occupied")
        }
        let dir = codexStaging(moveId)
        let staged = dir.appendingPathComponent("auth.json")
        do {
            try HostPaths.privateFolder(dir)
            try LoginVault.writePrivate(data, to: staged)
            try LoginVault.writePrivate(try JSONEncoder().encode(From(host: args.host, moveId: moveId)), to: dir.appendingPathComponent(Self.fromFile))
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return .refused(id, .invalid, "Couldn't write the login here.")
        }
        guard let written = try? Data(contentsOf: staged), LoginMove.sha(written) == sha else {
            try? FileManager.default.removeItem(at: dir)
            HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": "sha"])
            return .refused(id, .invalid, "sentWrong")
        }
        guard LoginCredential.complete(written, cli: "codex") else {
            try? FileManager.default.removeItem(at: dir)
            HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": "notALogin"])
            return .refused(id, .invalid, "notALogin")
        }
        HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": "staged"])
        return LoginMoveResult(id: id, ok: true)
    }

    private func codexImportCommit(_ args: ControlArgs, id: String) async -> LoginMoveResult {
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        let dir = codexStaging(moveId)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return codexPlaced(moveId) ? LoginMoveResult(id: id, ok: true, login: LinkAccount.main) : .refused(id, .invalid, "No such move here.")
        }
        if args.force != true, codexHeld != nil { return .refused(id, .invalid, "occupied") }
        do {
            if rename(dir.appendingPathComponent("auth.json").path, codexAuth.path) != 0 { throw POSIXError(.EIO) }
            _ = rename(dir.appendingPathComponent(Self.fromFile).path, codexHome.appendingPathComponent(Self.fromFile).path)
        } catch {
            return .refused(id, .invalid, "Couldn't put the login in place.")
        }
        try? FileManager.default.removeItem(at: dir)
        HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": "placed"])
        let signedIn = await codexSignedIn()
        HostJournal.note("login import", ["cli": "codex", "move": moveId, "outcome": signedIn ? "signedIn" : "signedOut"])
        return LoginMoveResult(id: id, ok: true, login: LinkAccount.main, signedIn: signedIn)
    }

    private func codexExportPrepare(_ args: ControlArgs, id: String) -> LoginMoveResult {
        guard let moveId = args.moveId else { return .refused(id, .invalid, "Name the move.") }
        lapse()
        if let other = saved.paused[Self.codexKey], other != moveId { return .refused(id, .invalid, "busy") }
        let running = codexChats()
        guard running == 0 else { return .refused(id, .invalid, "inUse:\(running)") }
        pause(Self.codexKey, moveId)
        guard let data = try? Data(contentsOf: codexAuth), !data.isEmpty else {
            unpause(Self.codexKey)
            return .refused(id, .goneLogin, "notThere")
        }
        HostJournal.note("login export", ["cli": "codex", "move": moveId, "outcome": "paused"])
        return LoginMoveResult(id: id, ok: true, data: data.base64EncodedString(), sha: LoginMove.sha(data))
    }
}
