import Foundation
import HostClient
import KoreCore
import Testing

@MainActor
@Suite(.serialized)
struct HostSyncTests {
    nonisolated static let binary: String? = {
        if let set = ProcessInfo.processInfo.environment["KORE_HOST_BIN"] { return set }
        return BuiltProducts.path("kore-host")
    }()

    @Test func decisions() {
        let a = SyncStat(size: 1, mtime: 1), b = SyncStat(size: 2, mtime: 2), c = SyncStat(size: 3, mtime: 3)
        #expect(HostSync.decide(mac: a, box: a, agreed: nil) == .agree)
        #expect(HostSync.decide(mac: b, box: a, agreed: a) == .push)
        #expect(HostSync.decide(mac: a, box: b, agreed: a) == .pull)
        #expect(HostSync.decide(mac: nil, box: a, agreed: a) == .deleteBox)
        #expect(HostSync.decide(mac: a, box: nil, agreed: a) == .deleteMac)
        #expect(HostSync.decide(mac: b, box: c, agreed: a) == .both)
        #expect(HostSync.decide(mac: nil, box: c, agreed: a) == .pull)
        #expect(HostSync.decide(mac: nil, box: c, agreed: nil, seed: true) == .deleteBox)
    }

    @Test func ignoreRules() throws {
        let root = scratch("kst")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, ".gitignore", "*.log\n/out/\n!keep.log\n")
        try write(root, "a.txt", "a")
        try write(root, "x.log", "x")
        try write(root, "keep.log", "k")
        try write(root, "out/o.txt", "o")
        try write(root, "deep/out/d.txt", "d")
        try write(root, "node_modules/m.js", "m")
        try write(root, "deep/.gitignore", "*.tmp\n")
        try write(root, "deep/t.tmp", "t")
        let files = Set(SyncTree(root: root).list().keys)
        #expect(files == [".gitignore", "a.txt", "keep.log", "deep/out/d.txt", "deep/.gitignore"])
    }

    @Test func boxPaths() {
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "a//b", "./a", "a/.", "a/", "a\0b", "a\nb", "a\u{1b}b",
                    "../../Library/LaunchAgents/com.google.keystone.agent.plist"] {
            #expect(!SyncPath.valid(bad), "\(bad)")
        }
        for good in ["a.txt", "sub/b.txt", "-rf", "it's $(touch x).md", "ünïcode/名前.txt", ".env", "a..b"] {
            #expect(SyncPath.valid(good), "\(good)")
        }
    }

    @Test func linkedFolders() throws {
        let root = scratch("ksl")
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appendingPathComponent("mac"), outside = root.appendingPathComponent("outside")
        try write(outside, "secret.txt", "s")
        try write(mac, "a.txt", "a")
        try FileManager.default.createSymbolicLink(at: mac.appendingPathComponent("docs"), withDestinationURL: outside)
        let tree = SyncTree(root: mac)
        #expect(!tree.plain("docs/secret.txt"))
        #expect(tree.stat("docs/secret.txt") == nil)
        #expect(tree.listChecked(at: "docs").files.isEmpty)
        #expect(tree.list().keys.sorted() == ["a.txt"])
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let round = SyncRound(tree: tree, manifest: SyncManifest(url: work.appendingPathComponent("m.tsv")), scratch: work, alias: "box", caseless: true)
        let plan = round.changes(mac: [], box: ["docs/secret.txt": SyncStat(size: 9, mtime: 9), "docs/new.txt": SyncStat(size: 1, mtime: 1)])
        #expect(plan.pulls == 0 && plan.both.isEmpty && plan.deleteMac.isEmpty)
        #expect(plan.skippedLinks)
    }

    @Test func caseClash() throws {
        let root = scratch("ksc")
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appendingPathComponent("mac"), work = root.appendingPathComponent("work")
        try write(mac, "other.txt", "o")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let list = work.appendingPathComponent("box.tsv")
        try Data("Foo.swift\t1\t1\nfoo.swift\t2\t2\nother.txt\t1\t1\n".utf8).write(to: list)
        let round = SyncRound(tree: SyncTree(root: mac), manifest: SyncManifest(url: work.appendingPathComponent("m.tsv")), scratch: work, alias: "box", caseless: true)
        let plan = round.whole(boxFile: list, seed: false)
        #expect(plan.clash == "Foo.swift and foo.swift")
        #expect(plan.pulls == 0)
    }

    @Test func shellWords() async throws {
        let root = scratch("ksw")
        defer { try? FileManager.default.removeItem(at: root) }
        let box = try fakeBox(root, base: root.appendingPathComponent("code"))
        let out = root.appendingPathComponent("out.txt")
        let hostile = "$(touch \(root.path)/pwned)'\"`id` -rf é"
        let said = await box.shell("printf %s \"$1\" > \"$2\"", [hostile, out.path])
        #expect(said.status == 0)
        #expect(read(root, "out.txt") == hostile)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("pwned").path))
        #expect(!SyncBox.validAlias("-oProxyCommand=x") && !SyncBox.validAlias("a:b") && !SyncBox.validAlias("a b") && SyncBox.validAlias("my-box.lan"))
    }

    @Test func nestedPairsRefused() throws {
        let root = scratch("ksn")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app"), other = root.appendingPathComponent("other")
        try write(app, "sub/a.txt", "a")
        try write(other, "b.txt", "b")
        let pairs = [SyncPair(mac: app.path, alias: "testbox", box: "/home/me/Code/app")]
        func refusal(_ mac: URL, _ box: String, alias: String = "testbox") -> String? { SyncPairs.refusal(mac: mac, alias: alias, box: box, in: pairs) }
        #expect(refusal(app.appendingPathComponent("sub"), "/home/me/Code/x")?.hasPrefix("Inside ") == true)
        #expect(refusal(root, "/home/me/Code/x")?.hasPrefix("Holds ") == true)
        #expect(refusal(app, "/home/me/Code/x")?.contains("already syncs with ~/Code/app on testbox") == true)
        #expect(SyncPairs.blocker(mac: app, alias: "testbox", box: "/home/me/Code/x", in: pairs) == pairs[0])
        #expect(SyncPairs.blocker(mac: other, alias: "testbox", box: "/home/me/Code/app", in: pairs) == nil)
        #expect(refusal(other, "/home/me/Code/app")?.hasPrefix("Already synced locally to") == true)
        #expect(refusal(other, "/home/me/Code/app/web")?.contains("~/Code/app on testbox") == true)
        #expect(refusal(other, "/home/me/Code")?.contains("~/Code/app on testbox") == true)
        #expect(refusal(other, "/home/me/Code/x") == nil)
        #expect(refusal(other, "/home/me/Code/app/web", alias: "otherbox") == nil)
        #expect(refusal(FileManager.default.homeDirectoryForCurrentUser, "/home/me/Code/x") != nil)
        #expect(SyncPairs.around(alias: "testbox", box: "/home/me/Code/app/web", in: pairs) == pairs[0])
        #expect(SyncPairs.around(alias: "testbox", box: "/home/me/Code/app", in: pairs) == nil)
        #expect(SyncPairs.around(alias: "testbox", box: "/home/me/Code/apple", in: pairs) == nil)
        #expect(SyncPairs.shown(box: "/home/me/Code/app") == "~/Code/app")
    }

    @Test(.enabled(if: binary != nil))
    func pairsWithAnEmptyBoxFolder() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("desk/app")
        try write(mac, "a.txt", "one")
        try write(mac, "sub/b.txt", "two")
        let box = try await rig.boxFolder("app")
        #expect(await rig.check(mac, box) == .go(.toBox))
        let pair = rig.pair(mac, box)
        #expect(SyncPairs.pair(alias: "testbox", box: box.path, rig.defaults) == pair)
        let sync = try rig.sync(pair)
        #expect(await until { read(box, "a.txt") == "one" && read(box, "sub/b.txt") == "two" })
        #expect(read(mac, "a.txt") == "one")
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func pairsAnEmptyMacFolder() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let box = try await rig.boxFolder("site")
        try write(box, "index.html", "<p>")
        try write(box, "css/s.css", "p{}")
        try write(box, ".git/HEAD", "ref")
        let mac = rig.root.appendingPathComponent("desk/site")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        #expect(await rig.check(mac, box) == .go(.toMac))
        let sync = try rig.sync(rig.pair(mac, box))
        #expect(await until { read(mac, "index.html") == "<p>" && read(mac, "css/s.css") == "p{}" })
        #expect(read(mac, ".git/HEAD") == nil)
        #expect(read(box, "index.html") == "<p>")
        #expect(await until { BoxLanding.isQuarantined(mac.appendingPathComponent("index.html").path) })
        #expect(await until { BoxLanding.isQuarantined(mac.appendingPathComponent("css").path) && BoxLanding.isQuarantined(mac.appendingPathComponent("css/s.css").path) })
        #expect(!BoxLanding.isQuarantined(mac.path))
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func bothHaveFilesAskToMerge() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let box = try await rig.boxFolder("both")
        try write(box, "box.txt", "made on the box")
        try write(box, "same.txt", "box version, longer")
        let mac = rig.root.appendingPathComponent("desk/both")
        try write(mac, "mac.txt", "made here")
        try write(mac, "same.txt", "mac version")
        #expect(await rig.check(mac, box) == .ask(HostSync.mergeQuestion, .merge))
        let sync = try rig.sync(rig.pair(mac, box))
        #expect(await until { read(mac, "box.txt") == "made on the box" && read(box, "mac.txt") == "made here" })
        #expect(await until { read(mac, "same (testbox).txt") == "box version, longer" && read(box, "same (testbox).txt") == "box version, longer" })
        #expect(read(mac, "same.txt") == "mac version")
        #expect(await until { read(box, "same.txt") == "mac version" })
        #expect(await until { BoxLanding.isQuarantined(mac.appendingPathComponent("same (testbox).txt").path) })
        #expect(await until { BoxLanding.isQuarantined(mac.appendingPathComponent("box.txt").path) })
        #expect(!BoxLanding.isQuarantined(mac.appendingPathComponent("same.txt").path) && !BoxLanding.isQuarantined(mac.appendingPathComponent("mac.txt").path))
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func rePairingAfterTheBoxIsForgottenMergesAndDeletesNothing() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let box = try await rig.boxFolder("again")
        try write(box, "box.txt", "made on the box")
        let mac = rig.root.appendingPathComponent("desk/again")
        try write(mac, "mac.txt", "made here")
        #expect(await rig.check(mac, box) == .ask(HostSync.mergeQuestion, .merge))
        var sync = try rig.sync(rig.pair(mac, box))
        #expect(await until { read(mac, "box.txt") != nil && read(box, "mac.txt") != nil })
        sync.stop()
        HostSync.drop(boxes: ["testbox"], root: rig.cache, defaults: rig.defaults)
        #expect(SyncPairs.all(rig.defaults).isEmpty)
        try FileManager.default.removeItem(at: mac.appendingPathComponent("box.txt"))
        #expect(await rig.check(mac, box) == .ask(HostSync.mergeQuestion, .merge))
        sync = try rig.sync(rig.pair(mac, box))
        #expect(await until { read(mac, "box.txt") == "made on the box" })
        #expect(read(box, "box.txt") == "made on the box" && read(box, "mac.txt") == "made here" && read(mac, "mac.txt") == "made here")
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func stopSyncingDeletesNothing() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("desk/keep")
        for i in 0..<5 { try write(mac, "f\(i).txt", "\(i)") }
        let box = try await rig.boxFolder("keep")
        let pair = rig.pair(mac, box)
        let sync = try rig.sync(pair)
        #expect(await until { read(box, "f4.txt") == "4" })
        try await settle(sync)
        HostSync.unpair(alias: "testbox", box: box.path, root: rig.cache, defaults: rig.defaults)
        #expect(SyncPairs.pair(alias: "testbox", box: box.path, rig.defaults) == nil)
        try write(mac, "after.txt", "mac only")
        try FileManager.default.removeItem(at: box.appendingPathComponent("f0.txt"))
        try await Task.sleep(for: .seconds(2))
        #expect(read(box, "after.txt") == nil)
        #expect(read(mac, "f0.txt") == "0")
        for i in 0..<5 { #expect(read(mac, "f\(i).txt") == "\(i)") }
        for i in 1..<5 { #expect(read(box, "f\(i).txt") == "\(i)") }
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func twoWays() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("proj")
        try write(mac, "a.txt", "one")
        try write(mac, "sub/b.txt", "two")
        try write(mac, "c.txt", "three")
        try write(mac, "debug.log", "ignored")
        try write(mac, ".gitignore", "*.log\n")
        try write(mac, "node_modules/x.js", "skipped")
        let odd = ["it's $(touch PWNED) x.md", "-rf", "ünï code.txt", "q\"uote`s`.txt"]
        for name in odd { try write(mac, name, name) }

        let pair = try await rig.copy(mac)
        #expect(rig.connection.folders.map(\.path).contains(pair.box))
        #expect(SyncPairs.pair(mac: mac.standardizedFileURL.path, rig.defaults) == pair)
        let copy = URL(fileURLWithPath: pair.box)
        var sync = try rig.sync(pair)
        #expect(await until { read(copy, "a.txt") == "one" && read(copy, "sub/b.txt") == "two" && odd.allSatisfy { read(copy, $0) == $0 } })
        #expect(read(copy, "debug.log") == nil)
        #expect(read(copy, "node_modules/x.js") == nil)
        #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent("PWNED").path))
        #expect(!FileManager.default.fileExists(atPath: mac.appendingPathComponent("PWNED").path))

        try await settle(sync)
        let before = sync.carried
        try write(mac, "a.txt", "mac edit")
        #expect(await until { read(copy, "a.txt") == "mac edit" })
        try await Task.sleep(for: .seconds(2))
        #expect(sync.carried == before + 1)

        try write(copy, "sub/b.txt", "box edit")
        #expect(await until { read(mac, "sub/b.txt") == "box edit" })
        try await Task.sleep(for: .seconds(2))
        #expect(sync.carried == before + 2)

        try FileManager.default.removeItem(at: mac.appendingPathComponent("a.txt"))
        #expect(await until { read(copy, "a.txt") == nil })

        try FileManager.default.moveItem(at: copy.appendingPathComponent("c.txt"), to: copy.appendingPathComponent("C.txt"))
        #expect(await until { (try? FileManager.default.contentsOfDirectory(atPath: mac.path))?.contains("C.txt") == true })
        try await settle(sync)
        #expect(read(mac, "C.txt") == "three" && read(copy, "C.txt") == "three")

        try write(mac, "data/keep.csv", "1,2")
        #expect(await until { read(copy, "data/keep.csv") == "1,2" })
        try write(mac, ".gitignore", "*.log\ndata/\n")
        #expect(await until { read(copy, ".gitignore") == "*.log\ndata/\n" })
        try await settle(sync)
        sync.stop()
        sync = try rig.sync(pair)
        try await settle(sync)
        #expect(read(mac, "data/keep.csv") == "1,2" && read(copy, "data/keep.csv") == "1,2")

        sync.stop()
        try write(mac, "C.txt", "mac side")
        try write(copy, "C.txt", "box side, longer")
        sync = try rig.sync(pair)
        #expect(await until { read(mac, "C (testbox).txt") == "box side, longer" && read(copy, "C (testbox).txt") == "box side, longer" })
        #expect(read(mac, "C.txt") == "mac side")
        #expect(await until { read(copy, "C.txt") == "mac side" })
        #expect(await until { sync.notice?.contains("Kept both") == true })
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func noBulkDeletes() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("many")
        for i in 0..<20 { try write(mac, "f\(i).txt", "\(i)") }
        let pair = try await rig.copy(mac)
        let copy = URL(fileURLWithPath: pair.box)
        var sync = try rig.sync(pair)
        #expect(await until { read(copy, "f19.txt") == "19" })
        try await settle(sync)
        sync.stop()

        let aside = rig.root.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: copy, to: aside)
        sync = try rig.sync(pair)
        #expect(await until { sync.notice?.contains("missing on testbox") == true })
        #expect(read(mac, "f0.txt") == "0" && read(mac, "f19.txt") == "19")
        sync.stop()

        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        sync = try rig.sync(pair)
        #expect(await until { sync.notice?.contains("is empty on testbox") == true })
        #expect(read(mac, "f0.txt") == "0" && read(mac, "f19.txt") == "19")
        sync.stop()
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.moveItem(at: aside, to: copy)

        for i in 0..<12 { try FileManager.default.removeItem(at: copy.appendingPathComponent("f\(i).txt")) }
        sync = try rig.sync(pair)
        #expect(await until { sync.askDeletes == 12 })
        #expect(read(mac, "f0.txt") == "0")
        sync.allowDeletes()
        #expect(await until { read(mac, "f0.txt") == nil && read(mac, "f11.txt") == nil })
        #expect(read(mac, "f12.txt") == "12")
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func oldPairsKeepWorking() async throws {
        let rig = try await Rig(Self.binary!)
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("work/app")
        try write(mac, "w.txt", "work")
        let box = try await rig.boxFolder("app")
        try write(box, "stale.txt", "from the clone")
        let old = SyncPair(mac: mac.standardizedFileURL.path, alias: "testbox", box: box.path, fresh: true)
        SyncPairs.save(old, rig.defaults)
        let sync = try rig.sync(old)
        #expect(await until { read(box, "w.txt") == "work" && read(box, "stale.txt") == nil })
        #expect(await until { SyncPairs.pair(mac: mac.standardizedFileURL.path, rig.defaults)?.fresh == nil })
        sync.stop()
    }

    @Test(.enabled(if: binary != nil))
    func aLimitedGrantPausesDeletesAndSaysWhy() async throws {
        let rig = try await Rig(Self.binary!, control: "act")
        defer { rig.end() }
        let mac = rig.root.appendingPathComponent("lim")
        try write(mac, "a.txt", "one")
        try write(mac, "b.txt", "two")
        let pair = try await rig.copy(mac)
        let copy = URL(fileURLWithPath: pair.box)
        let sync = try rig.sync(pair)
        #expect(await until { read(copy, "a.txt") == "one" && read(copy, "b.txt") == "two" })
        try await settle(sync)
        try FileManager.default.removeItem(at: mac.appendingPathComponent("a.txt"))
        #expect(await until { sync.notice == "Sync paused · " + BoxRequests.grantLine("testbox") })
        #expect(read(copy, "a.txt") == "one")
        sync.stop()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KORE_SYNC_BOX"] != nil))
    func realBox() async throws {
        let env = ProcessInfo.processInfo.environment
        let alias = try #require(env["KORE_SYNC_BOX"])
        let root = scratch("ksr")
        let mac = root.appendingPathComponent("kore-sync-check")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(mac, "a.txt", "one")
        try write(mac, "sub/b.txt", "two")
        try write(mac, "it's $(touch PWNED) x.md", "odd")
        let connection = HostConnection(alias: alias, grant: env["KORE_SYNC_GRANT"] ?? HostConnection.defaultGrant, cache: HostCache(alias: alias, root: root.appendingPathComponent("cache")))
        connection.retain()
        defer { connection.release() }
        let defaults = try #require(UserDefaults(suiteName: "kore-sync-real-\(UUID().uuidString)"))
        let box = try #require(SyncBox.ssh(alias))
        #expect(await until { connection.isOnline })
        let made = await box.shell("mkdir -p -- \"$HOME/Code/kore-sync-check\" && cd -- \"$HOME/Code/kore-sync-check\" && pwd")
        let path = made.out.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await connection.addFolder(path).get()
        #expect(await HostSync.check(mac: mac, alias: alias, box: path, via: box, pairs: []) == .go(.toBox))
        let pair = HostSync.pair(mac: mac, alias: alias, box: path, root: root.appendingPathComponent("cache"), defaults: defaults)
        print("real box copy: \(pair.box)")
        let sync = try #require(HostSync(pair: pair, connection: connection, box: box, root: root.appendingPathComponent("cache"), defaults: defaults))
        sync.start()
        func remote(_ path: String) async -> String? {
            let out = await box.shell("cat -- \"$1/$2\"", [pair.box, path])
            return out.status == 0 ? out.out : nil
        }
        var copied = false
        for _ in 0..<40 where !copied {
            copied = await remote("sub/b.txt") == "two"
            if copied { copied = await remote("it's $(touch PWNED) x.md") == "odd" }
            if !copied { try await Task.sleep(for: .milliseconds(500)) }
        }
        #expect(copied)
        try write(mac, "a.txt", "mac edit")
        var pushed = false
        for _ in 0..<40 where !pushed {
            pushed = await remote("a.txt") == "mac edit"
            if !pushed { try await Task.sleep(for: .milliseconds(500)) }
        }
        #expect(pushed)
        _ = await box.shell("printf 'box edit' > \"$1/sub/b.txt\"", [pair.box])
        #expect(await until { read(mac, "sub/b.txt") == "box edit" })
        print("real box: watching \(sync.boxWatches) carried \(sync.carried) rounds \(sync.rounds) notice \(sync.notice ?? "-")")
        sync.stop()
    }

    @MainActor
    final class Rig {
        let root: URL
        let connection: HostConnection
        let defaults: UserDefaults
        let box: SyncBox
        let cache: URL
        private let daemon: Process

        init(_ bin: String, control: String = "full") async throws {
            root = URL(fileURLWithPath: "/tmp/kbs-\(UUID().uuidString.prefix(6))")
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = FakeGh.path(env["PATH"])
            env["XDG_STATE_HOME"] = root.appendingPathComponent("state").path
            env["XDG_RUNTIME_DIR"] = root.appendingPathComponent("run").path
            env["XDG_CONFIG_HOME"] = root.appendingPathComponent("config").path
            let config = root.appendingPathComponent("config/kore-host/config.json")
            try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["folders": [String]()]).write(to: config)
            let allow = Process()
            allow.executableURL = URL(fileURLWithPath: bin)
            allow.arguments = ["allow", "laptop", "--control", control]
            allow.environment = env
            try allow.run()
            allow.waitUntilExit()
            daemon = Process()
            daemon.executableURL = URL(fileURLWithPath: bin)
            daemon.arguments = ["run"]
            daemon.environment = env
            try daemon.run()
            let socket = root.appendingPathComponent("run/kore-host/link.sock").path
            #expect(await until { FileManager.default.fileExists(atPath: socket) })
            cache = root.appendingPathComponent("cache")
            connection = HostConnection(alias: "testbox", cache: HostCache(alias: "testbox", root: cache)) {
                SSHTransport(executable: bin, arguments: ["attach", "--as", "laptop"], environment: env)
            }
            connection.retain()
            let connection = connection
            #expect(await until { connection.isOnline })
            defaults = UserDefaults(suiteName: "kore-sync-test-\(UUID().uuidString)")!
            box = try fakeBox(root, base: root.appendingPathComponent("code"))
        }

        func boxFolder(_ name: String) async throws -> URL {
            let url = root.appendingPathComponent("code/\(name)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return URL(fileURLWithPath: try await connection.addFolder(url.path).get().path)
        }

        func check(_ mac: URL, _ folder: URL) async -> HostSync.Check {
            await HostSync.check(mac: mac, alias: "testbox", box: folder.path, via: box, pairs: SyncPairs.all(defaults))
        }

        func pair(_ mac: URL, _ folder: URL) -> SyncPair {
            HostSync.pair(mac: mac, alias: "testbox", box: folder.path, root: cache, defaults: defaults)
        }

        func copy(_ mac: URL) async throws -> SyncPair {
            let folder = try await boxFolder(mac.lastPathComponent)
            #expect(await check(mac, folder) == .go(.toBox))
            return pair(mac, folder)
        }

        func sync(_ pair: SyncPair) throws -> HostSync {
            let sync = try #require(HostSync(pair: pair, connection: connection, box: box, root: cache, defaults: defaults))
            sync.start()
            return sync
        }

        func end() {
            connection.release()
            daemon.terminate()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func settle(_ sync: HostSync) async throws {
        var last = -1
        while last != sync.rounds {
            last = sync.rounds
            try await Task.sleep(for: .seconds(1))
        }
    }
}

private func scratch(_ prefix: String) -> URL {
    URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))")
}

private func fakeBox(_ root: URL, base: URL) throws -> SyncBox {
    let ssh = root.appendingPathComponent("fake-ssh")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("""
        #!/bin/sh
        master=0; path=
        while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
          case "$1" in -M) master=1 ;; ControlPath=*) path="${1#ControlPath=}" ;; esac
          shift
        done
        shift; shift
        if [ $master = 1 ]; then : > "$path"; /bin/sh -c "$*"; rm -f "$path"; exit 0; fi
        exec /bin/sh -c "$*"
        """.utf8).write(to: ssh)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
    return SyncBox.via(ssh.path, alias: "testbox", base: base.path)
}

private func write(_ root: URL, _ path: String, _ text: String) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    try Data(text.utf8).write(to: url)
    if let old, Date().timeIntervalSince1970.rounded(.down) <= old.timeIntervalSince1970.rounded(.down) {
        try FileManager.default.setAttributes([.modificationDate: old.addingTimeInterval(1)], ofItemAtPath: url.path)
    }
}

private func read(_ root: URL, _ path: String) -> String? {
    (try? Data(contentsOf: root.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
}
