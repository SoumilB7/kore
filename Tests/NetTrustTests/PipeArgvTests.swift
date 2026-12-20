import Foundation
import Testing

@testable import KoreNet

@Suite("Pipe argv")
struct PipeArgvTests {
    @Test(arguments: [
        ["rsync", "--server", "-g", "-l", "-o", "-p", "-D", "-r", "-t", "--dirs", ".", "'/home/u/small/'"],
        ["rsync", "--server", "--sender", "-g", "-l", "-o", "-p", "-D", "-r", "-t", "--dirs", ".", "/home/u/r/"],
        ["rsync", "--server", "--sender", "-g", "-l", "-o", "-p", "-D", "-t", "--relative", "--dirs", "--files-from=-", "--from0", ".", "/home/u/r/"],
        ["rsync", "--server", "--delete-before", "-c", "-l", "--partial", "-p", "-r", "-t", "-z", "--dirs", ".", "/home/u/small/"],
        ["rsync", "--server", "-logDtpre.iLsfxCIvu", "--timeout=60", "--partial", ".", "/home/u/My\\ Code/"],
        ["rsync", "--server", "--sender", "-logDtprze.iLsfxCIvu", ".", "'/home/u/it'\\''s/'"],
    ])
    func takesBothClientsForms(_ words: [String]) throws {
        let argv = try PipeArgv.parse(words)
        #expect(argv.paths.allSatisfy { $0.hasPrefix("/") && !$0.hasPrefix("/'") && !$0.contains("\\") })
        #expect(argv.sender == words.contains("--sender"))
    }

    @Test(arguments: [
        ["rsync", "--server", "--sender", "-g", "-l", "-o", "-p", "-t", "-z", "--relative", "--dirs", "--safe-links", "--bwlimit=512", "--files-from=-", "--from0", ".", "/home/u/w/"],
        ["rsync", "--server", "-g", "-l", "-o", "-p", "-D", "-t", "-z", "--relative", "--dirs", "--ignore-times", "--bwlimit=512", ".", "/home/u/w/"],
        ["rsync", "--server", "--sender", "--delete-before", "-g", "-l", "-o", "-p", "-r", "-t", "--dirs", "--safe-links", ".", "/home/u/w/"],
    ])
    func takesTheMacsSyncAsItsRsyncSendsIt(_ words: [String]) throws {
        let argv = try PipeArgv.parse(words)
        #expect(argv.options == Array(words.dropFirst(2).dropLast(2).filter { $0 != "--sender" }) && argv.paths == ["/home/u/w/"])
    }

    @Test func unquotesAsTheShellWould() throws {
        #expect(try PipeArgv.parse(["rsync", "--server", "-r", ".", "'/home/u/a b/'"]).paths == ["/home/u/a b/"])
        #expect(try PipeArgv.parse(["rsync", "--server", "-r", ".", "/home/u/a\\ b"]).paths == ["/home/u/a b"])
        #expect(try PipeArgv.parse(["rsync", "--server", "-r", ".", "\"/home/u/q\\\"\""]).paths == ["/home/u/q\""])
        #expect(try PipeArgv.parse(["rsync", "--server", "-r", ".", "'/home/u/it'\\''s'"]).paths == ["/home/u/it's"])
    }

    @Test(arguments: [
        (["sh", "-c", "id"], PipeArgv.Refusal.notRsync),
        (["rsync", "-r", ".", "/home/u"], .notServer),
        (["rsync", "--server", "-e", "ssh", ".", "/home/u"], .refused("-e")),
        (["rsync", "--server", "--rsync-path=/bin/sh", ".", "/home/u"], .refused("--rsync-path")),
        (["rsync", "--server", "--remove-source-files", ".", "/home/u"], .refused("--remove-source-files")),
        (["rsync", "--server", "--log-file=/tmp/x", ".", "/home/u"], .refused("--log-file")),
        (["rsync", "--server", "--backup-dir=/tmp", ".", "/home/u"], .refused("--backup-dir")),
        (["rsync", "--server", "--link-dest=/etc", ".", "/home/u"], .refused("--link-dest")),
        (["rsync", "--server", "--compare-dest=/etc", ".", "/home/u"], .refused("--compare-dest")),
        (["rsync", "--server", "--temp-dir=/tmp", ".", "/home/u"], .refused("--temp-dir")),
        (["rsync", "--server", "-L", ".", "/home/u"], .refused("-L")),
        (["rsync", "--server", "-rk", ".", "/home/u"], .refused("-k")),
        (["rsync", "--server", "-K", ".", "/home/u"], .refused("-K")),
        (["rsync", "--server", "-logDtpHre.iLsfxCIvu", ".", "/home/u"], .refused("-H")),
        (["rsync", "--server", "-rs", ".", "/home/u"], .refused("-s")),
        (["rsync", "--server", "--files-from=/etc/passwd", ".", "/home/u"], .badValue("--files-from")),
        (["rsync", "--server", "--timeout=forever", ".", "/home/u"], .badValue("--timeout")),
        (["rsync", "--server", "--daemon", ".", "/home/u"], .refused("--daemon")),
        (["rsync", "--server", "-R", "--no-implied-dirs", ".", "/home/u"], .unknown("--no-implied-dirs")),
        (["rsync", "--server", "--made-up", ".", "/home/u"], .unknown("--made-up")),
        (["rsync", "--server", "-r", "."], .noPaths),
        (["rsync", "--server", "-r", "/home/u"], .noPaths),
        (["rsync", "--server", "-r", ".", "home/u"], .badPath("home/u")),
        (["rsync", "--server", "-r", ".", "/home/u/../../etc"], .badPath("/home/u/../../etc")),
        (["rsync", "--server", "-r", ".", "/home/$USER"], .shell("/home/$USER")),
        (["rsync", "--server", "-r", ".", "/home/u;id"], .shell("/home/u;id")),
        (["rsync", "--server", "-r", ".", "`id`"], .shell("`id`")),
        (["rsync", "--server", "-r", ".", "~/x"], .shell("~/x")),
        (["rsync", "--server", "-r", ".", "'/home/u"], .shell("'/home/u")),
        (["rsync", "--server", "--server", ".", "/home/u"], .refused("--server")),
    ] as [([String], PipeArgv.Refusal)])
    func refuses(_ words: [String], _ why: PipeArgv.Refusal) {
        #expect(throws: why) { try PipeArgv.parse(words) }
    }

    @Test func theCommandRunsWithTheForcedOptions() throws {
        let argv = try PipeArgv.parse(["rsync", "--server", "--sender", "-r", ".", "/x"])
        #expect(argv.command(rsync: "/usr/bin/rsync", paths: ["/home/u/x"]) == [
            "/usr/bin/rsync", "--server", "--sender", "-r", "--no-specials", "--no-devices", "--timeout=60", ".", "/home/u/x",
        ])
        let timed = try PipeArgv.parse(["rsync", "--server", "--timeout=30", "-r", ".", "/x"])
        #expect(!timed.command().contains("--timeout=60") && timed.command().contains("--timeout=30"))
    }

    @Test(arguments: [true, false])
    func takesTheMacsOwnServerArgvUnderAPace(_ push: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kore-argv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x\n".utf8).write(to: dir.appendingPathComponent("src/a"))
        let said = dir.appendingPathComponent("argv.txt"), shell = dir.appendingPathComponent("rsh")
        try Data("#!/bin/sh\nshift\nprintf '%s\\n' \"$@\" > '\(said.path)'\nexit 1\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let local = dir.appendingPathComponent("src").path + "/", remote = "box:/home/u/dst/"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        process.arguments = ["-a", "-z", "--timeout=60", "--ignore-times", "--stats", "--bwlimit=300", "-e", shell.path] + (push ? [local, remote] : [remote, local])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let words = try String(contentsOf: said, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(words.contains("--bwlimit=300"), "openrsync hands the pace to the box: \(words)")
        let argv = try PipeArgv.parse(words)
        #expect(argv.sender == !push && argv.options.contains("--bwlimit=300"))
        for bad in ["--bwlimit=0", "--bwlimit=5k", "--bwlimit=-1", "--bwlimit"] {
            #expect(throws: PipeArgv.Refusal.badValue("--bwlimit")) { try PipeArgv.parse(["rsync", "--server", bad, ".", "/home/u/x"]) }
        }
    }

    @Test func piecesRoundTrip() {
        for piece in [PipeWire.Piece.data(Data([1, 2, 3])), .data(Data()), .eof, .exit(0), .exit(23), .exit(-1)] {
            #expect(PipeWire.decode(PipeWire.encode(piece)) == piece)
        }
        #expect(PipeWire.decode(Data([9])) == nil && PipeWire.decode(Data([1, 0])) == nil && PipeWire.decode(Data()) == nil)
    }
}
