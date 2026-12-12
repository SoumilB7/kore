import Foundation
import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@MainActor
@Suite("resumable carries", .serialized)
struct CarryResumeTests {
    struct Box {
        let rig: BoxRig
        let connection: HostConnection
        var work: String { rig.folder.path }
        @MainActor func carry(_ ssh: SyncBox) -> CarryBox { CarryBox(alias: connection.alias, files: connection, ssh: ssh) }
    }

    func box(_ alias: String) async throws -> Box {
        let rig = try BoxRig()
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        return Box(rig: rig, connection: connection)
    }

    func finish(_ boxes: Box...) {
        for box in boxes {
            box.connection.release()
            box.rig.finish()
        }
    }

    func scratch() throws -> String {
        let path = "/tmp/kcr-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func tree(_ parent: String, _ name: String = "proj") throws -> String {
        let root = parent + "/" + name
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        let big = randomBytes(6_000_000)
        try big.write(to: URL(fileURLWithPath: root + "/big.bin"))
        try Data("hello\n".utf8).write(to: URL(fileURLWithPath: root + "/a.txt"))
        try Data("deep\n".utf8).write(to: URL(fileURLWithPath: root + "/sub/b.md"))
        return root
    }

    func sent(_ log: String) -> Int {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int($0) }.reduce(0, +)
    }

    func names(_ folder: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }

    @Test func theCheckpointRoundTripsOnDisk() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let journals = CarryJournals(directory: URL(fileURLWithPath: folder + "/transfers"))
        var journal = CarryJournal(
            items: [CarryItem(source: .mac("/Users/me/NCDEX")), CarryItem(source: .box(alias: "two", path: "/srv/a.md"), name: "a 2.md", replace: true)],
            into: .box(alias: "mybox", path: "/home/me/work"), move: true)
        journal.items[0].count = CarryCount(files: 115_013, bytes: 2_123_694_504, dir: true)
        journal.total = 2_123_694_504
        journal.bytes = 601_100_000
        journal.done = 1
        journal.placed = true
        journal.state = .paused
        journal.landed = [.box(alias: "mybox", path: "/home/me/work/NCDEX")]
        journal.updated = Date(timeIntervalSince1970: 1_800_000_000.25)
        journals.save(journal)
        #expect(journals.load(journal.id) == journal)
        #expect(journals.all() == [journal])
        let landing = journal.landing(0)
        #expect(landing.parent == journal.folder && landing.name.hasPrefix(".NCDEX.kore-") && FileCarry.isStaging(landing.name))
        #expect(journal.landing(1).name.hasPrefix(".a 2.md.kore-") && FileCarry.isStaging(journal.landing(1).name))
        try Data("{".utf8).write(to: journals.directory.appendingPathComponent("broken.json"))
        try FileManager.default.createDirectory(at: journals.staging(journal.id), withIntermediateDirectories: true)
        #expect(journals.all().map(\.id) == [journal.id])
        #expect(!FileManager.default.fileExists(atPath: journals.directory.appendingPathComponent("broken.json").path))
        journals.remove(journal.id)
        #expect(journals.all().isEmpty && journals.load(journal.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: journals.staging(journal.id).path))
        #expect(journals.claim() && journals.claim())
        #expect(LinkFiles.copyLanding("/srv/w/.a.kore-12345678") == LinkFiles.copyLanding("/srv/w/.a.kore-12345678"))
        #expect(LinkFiles.copyLanding("/srv/w/x").hasPrefix("/srv/w/.x.kore-") && FileCarry.isStaging((LinkFiles.copyLanding("/srv/w/x") as NSString).lastPathComponent))
        #expect(LinkFiles.copyLanding("/srv/w/x") != LinkFiles.copyLanding("/srv/w/y"))
    }

    @Test func aCarryInterruptedByARekeyGoesOnUnderTheNewKey() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = mac + "/proj"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        let bytes = randomBytes(1_200_000)
        try bytes.write(to: URL(fileURLWithPath: source + "/big.bin"))
        try Data("hello\n".utf8).write(to: URL(fileURLWithPath: source + "/a.txt"))
        let count = try #require(CarryCount.mac(source))
        let support = URL(fileURLWithPath: mac + "/Kore")
        let journals = CarryJournals(directory: support.appendingPathComponent("transfers"))
        let old = "rekey-box", new = UUID().uuidString.lowercased()
        let log = mac + "/sent.log"
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: old, path: b.work), move: true,
            boxes: [old: b.carry(try relaySSH(b.rig.root, name: "cut", limit: 500_000, log: log))], journals: journals)
        let stopped = await first.run()
        first.interrupt()
        #expect(stopped.interrupted && stopped.landed.isEmpty && CarryCount.mac(source) == count)
        let before = try #require(journals.load(first.id))
        let partial = CarryCount.mac(before.landing(0).path)?.bytes ?? 0
        #expect(partial > 0 && partial < count.bytes, "\(partial)")

        let defaults = try #require(UserDefaults(suiteName: "kore-carry-\(UUID().uuidString)"))
        #expect(try NodeMigration(root: support, defaults: defaults).rekey(from: old, to: NodeID(new)) == .done)
        let moved = try #require(journals.load(first.id))
        #expect(moved.id == before.id && moved.items == before.rekeyed(old, new).items && moved.state == .running && moved.move)
        #expect(moved.folder == .box(alias: new, path: b.work) && moved.landing(0).path == before.landing(0).path)
        #expect(before.rekeyed(old, new).folder == moved.folder)

        try FileManager.default.removeItem(atPath: log)
        b.connection.rekey(to: new)
        let second = FileCarry(resuming: moved, boxes: [new: b.carry(try relaySSH(b.rig.root, name: "count", limit: 0, log: log))], journals: journals)
        let done = await second.run()
        #expect(done.failure == nil && done.landed == [.box(alias: new, path: b.work + "/proj")])
        #expect(CarryCount.mac(b.work + "/proj") == count && !FileManager.default.fileExists(atPath: source))
        #expect((try? Data(contentsOf: URL(fileURLWithPath: b.work + "/proj/big.bin"))) == bytes)
        #expect(sent(log) > 0 && sent(log) < Int(count.bytes), "\(sent(log)) of \(count.bytes)")
        #expect(journals.load(first.id) == nil)
    }

    @Test func aCutOffRsyncGoesOnFromItsCheckpointSendingOnlyTheRest() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(mac)
        let count = try #require(CarryCount.mac(source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let log = mac + "/sent.log"
        let cut = try relaySSH(b.rig.root, name: "cut", limit: 3_000_000, log: log)
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: true,
            boxes: ["one": b.carry(cut)], journals: journals)
        let stopped = await first.run()
        #expect(stopped.interrupted && !stopped.paused && !stopped.cancelled && stopped.landed.isEmpty)
        #expect(!first.steps.contains("trash proj") && CarryCount.mac(source) == count)
        let checkpoint = try #require(journals.load(first.id))
        #expect(checkpoint.state == .running && checkpoint.done == 0 && checkpoint.items[0].count == count)
        let landing = checkpoint.landing(0)
        let partial = CarryCount.mac(landing.path)?.bytes ?? 0
        #expect(partial > 1_000_000 && partial < count.bytes, "\(partial)")
        #expect(sent(log) <= 3_000_000)

        try FileManager.default.removeItem(atPath: log)
        var again = try #require(journals.load(first.id))
        again.move = false
        let counting = try relaySSH(b.rig.root, name: "count", limit: 0, log: log)
        let second = FileCarry(resuming: again, boxes: ["one": b.carry(counting)], journals: journals)
        var told: [Int64] = []
        second.onProgress = { told.append(second.bytes) }
        let done = await second.run()
        #expect(done.failure == nil && done.landed == [.box(alias: "one", path: b.work + "/proj")])
        #expect(second.steps == ["resume proj", "verify proj"])
        #expect(CarryCount.mac(b.work + "/proj") == count && names(b.work) == ["proj"])
        #expect(FileManager.default.contentsEqual(atPath: source + "/big.bin", andPath: b.work + "/proj/big.bin"))
        #expect(sent(log) > 0 && sent(log) < Int(count.bytes) * 7 / 10, "\(sent(log)) of \(count.bytes)")
        #expect(told.first.map { $0 >= checkpoint.bytes } ?? false)
        #expect(journals.load(first.id) == nil && journals.all().isEmpty)
        #expect(CarryCount.mac(source) == count)
    }

    @Test func overSSHTheBoxDropsWhatTheSourceLacksItselfNeverRsyncDelete() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(mac)
        let count = try #require(CarryCount.mac(source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let cut = try relaySSH(b.rig.root, name: "cut", limit: 3_000_000, log: mac + "/sent.log")
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: false,
            boxes: ["one": b.carry(cut)], journals: journals)
        #expect(await first.run().interrupted)
        let checkpoint = try #require(journals.load(first.id))
        let landing = checkpoint.landing(0).path
        try Data("stale\n".utf8).write(to: URL(fileURLWithPath: landing + "/stale.txt"))
        let said = mac + "/ssh.args"
        let ssh = URL(fileURLWithPath: mac + "/args-ssh")
        try Data("""
            #!/bin/sh
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            shift; shift
            echo "$*" >> '\(said)'
            exec /bin/sh -c "$*"
            """.utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let second = FileCarry(resuming: checkpoint, boxes: ["one": b.carry(SyncBox.via(ssh.path, alias: "local", base: b.rig.root.path))], journals: journals)
        let done = await second.run()
        #expect(done.failure == nil && done.landed == [.box(alias: "one", path: b.work + "/proj")])
        #expect(CarryCount.mac(b.work + "/proj") == count && !FileManager.default.fileExists(atPath: b.work + "/proj/stale.txt"))
        let lines = try String(contentsOfFile: said, encoding: .utf8)
        #expect(lines.contains("rsync") && !lines.contains("--del"), "\(lines)")
    }

    @Test func aRevokeMidCarryOverAPipeStopsItWhereItWasAndItGoesOnAfter() async throws {
        let b = try await box("one")
        let mac = try scratch()
        let pipe = try PipeRig(home: b.rig.root, pipes: HostPipes(home: b.rig.root.path, rsync: "/usr/bin/rsync", forced: PipeRig.macForced))
        defer {
            finish(b)
            pipe.finish()
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = mac + "/proj"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try bytes(32 << 20, seed: 5).write(to: URL(fileURLWithPath: source + "/big.bin"))
        try Data("hello\n".utf8).write(to: URL(fileURLWithPath: source + "/a.txt"))
        let count = try #require(CarryCount.mac(source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let work = b.work
        let pipes = pipe.pipes
        let revoke = Task.detached {
            let end = Date().addingTimeInterval(20)
            while Date() < end {
                let landings = ((try? FileManager.default.contentsOfDirectory(atPath: work)) ?? []).filter { $0.hasPrefix(".proj.kore-") }
                let landed = landings.reduce(0) { sum, name in
                    let walk = FileManager.default.enumerator(atPath: work + "/" + name)
                    var size = 0
                    while let file = walk?.nextObject() as? String { size += (walk?.fileAttributes?[.size] as? Int) ?? 0; _ = file }
                    return sum + size
                }
                if landed > 2 << 20 { return pipes.stop { _ in true } }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: work), move: false,
            boxes: ["one": b.carry(pipe.syncBox())], journals: journals)
        let stopped = await first.run()
        await revoke.value
        #expect(stopped.interrupted && !stopped.cancelled && stopped.landed.isEmpty)
        #expect(CarryCount.mac(source) == count)
        let checkpoint = try #require(journals.load(first.id))
        #expect(checkpoint.state == .running && checkpoint.done == 0 && checkpoint.items[0].count == count)
        let partial = CarryCount.mac(checkpoint.landing(0).path)?.bytes ?? 0
        #expect(partial > 0 && partial < count.bytes, "\(partial)")

        let second = FileCarry(resuming: checkpoint, boxes: ["one": b.carry(pipe.syncBox())], journals: journals)
        let done = await second.run()
        #expect(done.failure == nil && done.landed == [.box(alias: "one", path: work + "/proj")])
        #expect(FileManager.default.contentsEqual(atPath: source + "/big.bin", andPath: work + "/proj/big.bin"))
        #expect(journals.load(first.id) == nil)
        #expect(pipe.asked.withLock { $0.count } >= 2)
    }

    @Test func pauseKeepsTheLandingAndCancelRemovesIt() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(mac)
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let cut = try relaySSH(b.rig.root, name: "cut", limit: 3_000_000, log: "")
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: true,
            boxes: ["one": b.carry(cut)], journals: journals)
        #expect(await first.run().interrupted)
        let landing = first.journal.landing(0).path
        #expect(FileManager.default.fileExists(atPath: landing))

        let slow = FileCarry(resuming: try #require(journals.load(first.id)), boxes: ["one": b.carry(try fakeSlowSSH(b.rig.root))], journals: journals)
        let running = Task { await slow.run() }
        try await Task.sleep(for: .milliseconds(400))
        slow.pause()
        let paused = await running.value
        #expect(paused.paused && paused.resumable && !paused.cancelled)
        #expect(journals.load(first.id)?.state == .paused && FileManager.default.fileExists(atPath: landing))

        let gone = FileCarry(resuming: try #require(journals.load(first.id)), boxes: ["one": b.carry(try fakeSSH(b.rig.root))], journals: journals)
        await gone.discard()
        #expect(!FileManager.default.fileExists(atPath: landing) && names(b.work).isEmpty)
        #expect(journals.load(first.id) == nil && CarryCount.mac(source)?.files == 3)

        let cancelled = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: true,
            boxes: ["one": b.carry(cut)], journals: journals)
        #expect(await cancelled.run().interrupted)
        let again = FileCarry(resuming: cancelled.journal, boxes: ["one": b.carry(try fakeSlowSSH(b.rig.root))], journals: journals)
        let going = Task { await again.run() }
        try await Task.sleep(for: .milliseconds(400))
        again.cancel()
        let ended = await going.value
        #expect(ended.cancelled && names(b.work).isEmpty && journals.all().isEmpty)
    }

    @Test func aCopyThatDoesntMatchKeepsItsLandingAndNeverTrashesTheSource() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(mac)
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let stray = b.rig.root.appendingPathComponent("stray-ssh")
        try Data("""
            #!/bin/sh
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            shift; shift
            /bin/sh -c "$*"
            status=$?
            for d in "\(b.work)"/.proj.kore-*; do [ -d "$d" ] && rm -f "$d/a.txt"; done
            exit $status
            """.utf8).write(to: stray)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stray.path)
        let carry = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: true,
            boxes: ["one": b.carry(SyncBox.via(stray.path, alias: "local", base: b.rig.root.path))], journals: journals)
        let outcome = await carry.run()
        let failure = try #require(outcome.failure)
        #expect(!outcome.resumable && failure.contains("didn't match: 2 of 3 files"), "\(failure)")
        #expect(carry.steps == ["copy proj", "verify proj", "verify proj", "verify proj"])
        #expect(!carry.steps.contains("trash proj") && CarryCount.mac(source)?.files == 3)
        #expect(FileManager.default.fileExists(atPath: carry.journal.landing(0).path))
        #expect(journals.load(carry.id)?.state == .failed)

        var placed = try #require(journals.load(carry.id))
        try FileManager.default.moveItem(atPath: placed.landing(0).path, toPath: b.work + "/proj")
        placed.placed = true
        let check = FileCarry(resuming: placed, boxes: ["one": b.carry(try fakeSSH(b.rig.root))], journals: journals)
        let checked = await check.run()
        #expect(checked.failure?.contains("original stayed") == true && check.steps == ["verify proj"])
        #expect(CarryCount.mac(source)?.files == 3)
    }

    @Test func aTreeOfManyFilesLandsWholeWhileItsLandingIsMeasured() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = mac + "/deps"
        for folder in 0..<200 {
            let path = source + "/p\(folder)/lib"
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            for file in 0..<100 {
                FileManager.default.createFile(atPath: path + "/f\(file).js", contents: Data(repeating: 97, count: (folder * 7 + file) % 300))
            }
        }
        let count = try #require(CarryCount.mac(source))
        #expect(count.files == 20_000)
        let carry = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: b.work), move: false,
            boxes: ["one": b.carry(try fakeSSH(b.rig.root))])
        carry.pollEvery = .milliseconds(20)
        let done = await carry.run()
        #expect(done.failure == nil && carry.steps == ["copy deps", "verify deps"])
        #expect(CarryCount.mac(b.work + "/deps") == count && names(b.work) == ["deps"])
    }

    @Test func boxToBoxGoesOnThroughTheMacsKeptFolder() async throws {
        let a = try await box("one"), b = try await box("two")
        let mac = try scratch()
        defer {
            finish(a, b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(a.work)
        let count = try #require(CarryCount.mac(source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let log = mac + "/sent.log"
        let first = FileCarry(items: [CarryItem(source: .box(alias: "one", path: source))], into: .box(alias: "two", path: b.work), move: true,
            boxes: ["one": a.carry(try fakeSSH(a.rig.root)), "two": b.carry(try relaySSH(b.rig.root, name: "cut", limit: 3_000_000, log: ""))],
            journals: journals)
        let stopped = await first.run()
        #expect(stopped.interrupted)
        let kept = journals.staging(first.id).appendingPathComponent(first.journal.items[0].token).path
        #expect(CarryCount.mac(kept) == count)
        #expect((CarryCount.mac(first.journal.landing(0).path)?.bytes ?? 0) < count.bytes)
        #expect(CarryCount.mac(source) == count)

        let second = FileCarry(resuming: try #require(journals.load(first.id)),
            boxes: ["one": a.carry(try fakeSSH(a.rig.root)), "two": b.carry(try relaySSH(b.rig.root, name: "count", limit: 0, log: log))],
            journals: journals)
        let done = await second.run()
        #expect(done.failure == nil && done.landed == [.box(alias: "two", path: b.work + "/proj")])
        #expect(CarryCount.mac(b.work + "/proj") == count && names(b.work) == ["proj"])
        #expect(sent(log) > 0 && sent(log) < Int(count.bytes) * 7 / 10, "\(sent(log)) of \(count.bytes)")
        #expect(!FileManager.default.fileExists(atPath: source))
        #expect(!FileManager.default.fileExists(atPath: journals.staging(first.id).path) && journals.all().isEmpty)
    }

    @Test func aBoxCopyGoesOnFromItsLanding() async throws {
        let b = try await box("one")
        let mac = try scratch()
        defer {
            finish(b)
            try? FileManager.default.removeItem(atPath: mac)
        }
        let source = try tree(b.work)
        let count = try #require(CarryCount.mac(source))
        try FileManager.default.createDirectory(atPath: b.work + "/dest", withIntermediateDirectories: true)
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        var journal = CarryJournal(items: [CarryItem(source: .box(alias: "one", path: source))], into: .box(alias: "one", path: b.work + "/dest"), move: false)
        let inner = LinkFiles.copyLanding(journal.landing(0).path)
        try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: source + "/a.txt", toPath: inner + "/a.txt")
        journal.bytes = 6
        journals.save(journal)
        let carry = FileCarry(resuming: journal, boxes: ["one": b.carry(try fakeSSH(b.rig.root))], journals: journals)
        let done = await carry.run()
        #expect(done.failure == nil && CarryCount.mac(b.work + "/dest/proj") == count)
        #expect(names(b.work + "/dest") == ["proj"] && journals.all().isEmpty)
    }
}

@MainActor
func relaySSH(_ root: URL, name: String, limit: Int, log: String) throws -> SyncBox {
    let relay = root.appendingPathComponent("relay.pl")
    try Data(#"""
        use strict; use IO::Select; use POSIX ":sys_wait_h";
        my ($limit, $log, $cmd) = @ARGV;
        my $pid = open(my $child, "|-", "/bin/sh", "-c", $cmd) or die "spawn";
        binmode STDIN; binmode $child; open(STDOUT, ">", "/dev/null");
        my $sel = IO::Select->new(\*STDIN); my ($sent, $status) = (0, undef);
        LOOP: while (1) {
          if (waitpid($pid, WNOHANG) > 0) { $status = $?; last }
          next unless $sel->can_read(0.1);
          my $n = sysread(STDIN, my $buf, 65536);
          if (!defined $n) { next if $!{EAGAIN}; last }
          last if $n == 0;
          if ($limit > 0 && $sent + $n > $limit) { $buf = substr($buf, 0, $limit - $sent); $n = length $buf; }
          my $off = 0;
          while ($off < $n) { my $w = syswrite($child, $buf, $n - $off, $off); last LOOP unless defined $w; $off += $w }
          $sent += $n;
          last if $limit > 0 && $sent >= $limit;
        }
        if ($log ne "") { open(my $l, ">>", $log); print $l "$sent\n"; close $l }
        close $child;
        $status = $? unless defined $status;
        exit($limit > 0 ? 1 : $status >> 8);
        """#.utf8).write(to: relay)
    let ssh = root.appendingPathComponent(name + "-ssh")
    try Data("""
        #!/bin/sh
        while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
        shift; shift
        exec /usr/bin/perl '\(relay.path)' \(limit) '\(log)' "$*"
        """.utf8).write(to: ssh)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
    return SyncBox.via(ssh.path, alias: "local", base: root.path)
}
