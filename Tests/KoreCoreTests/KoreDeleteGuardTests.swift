import AgentTools
import Foundation
import Testing

@testable import KoreCore

/// The delete guard for a chat an Arsenal chat opened (the owner via Kore-main, 2026-12-03,
/// scratch/arsenal-exp2): what a Claude Bash line or a Codex command would delete, Codex's
/// patches' Delete File, the card's one line, and the hook's ask, in any mode, only when guarded.
@Suite("Helper delete guard: the reading and the hook")
struct KoreDeleteGuardTests {
    /// A scratch folder: `old/`, `old-notes.md`, `kept.md`, `dir/a.txt`.
    static let folder: String = {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("kore-delete-guard-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: base.appendingPathComponent("old"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: base.appendingPathComponent("dir"), withIntermediateDirectories: true)
        for name in ["old-notes.md", "kept.md", "dir/a.txt"] { FileManager.default.createFile(atPath: base.appendingPathComponent(name).path, contents: Data("x".utf8)) }
        return base.path
    }()

    static func deletes(_ command: String) -> [String]? { KoreDeleteGuard.deletes(command, cwd: folder, environment: ["HOME": "/Users/someone"]) }

    // MARK: Claude's Bash lines

    @Test(arguments: [
        ("rm old-notes.md", ["old-notes.md"]),
        ("rm -rf old/ old-backup/ old-notes.md", ["old/", "old-backup/", "old-notes.md"]),
        ("rmdir old", ["old"]),
        ("unlink old-notes.md", ["old-notes.md"]),
        ("/bin/rm -- -odd", ["-odd"]),
        ("git rm old-notes.md", ["old-notes.md"]),
        ("git clean -fd", ["untracked files"]),
        ("git -C sub clean -f old", ["untracked files in old"]),
        ("find . -name '*.bak' -delete", ["."]),
        ("find old -type f -exec rm {} +", ["old"]),
        ("cd old && rm notes.txt", ["notes.txt"]),
        ("ls && sudo rm -f /tmp/x", ["/tmp/x"]),
        ("bash -c 'rm -r old'", ["old"]),
        ("find . -name '*.log' | xargs rm", []),
    ])
    func whatALineDeletes(_ command: String, _ expected: [String]) {
        #expect(Self.deletes(command) == expected, "\(command)")
    }

    @Test(arguments: [
        "ls -la old", "cat rm.txt", "echo rm -rf old", "git rm --cached old-notes.md", "git clean -n", "git clean -fdn", "git status",
        "find . -name '*.bak'", "mv kept.md new-name.md", "mv -n kept.md old-notes.md", "npm run clean", "grep -r rm .",
    ])
    func whatDeletesNothing(_ command: String) {
        #expect(Self.deletes(command) == nil, "\(command)")
    }

    // MARK: Replacing an existing file whole (owner, 2026-12-03)

    static func replaces(_ command: String) -> [String]? {
        KoreDeleteGuard.check(command, cwd: folder, environment: ["HOME": "/Users/someone"])?.replaces
    }

    @Test(arguments: [
        ("mv kept.md old-notes.md", ["old-notes.md"]),
        ("mv a.txt dir", ["dir/a.txt"]),
        ("cp kept.md old-notes.md", ["old-notes.md"]),
        ("cp -f a.txt dir/", ["dir/a.txt"]),
        ("echo hi > kept.md", ["kept.md"]),
        ("echo hi >kept.md", ["kept.md"]),
        ("make 2> kept.md", ["kept.md"]),
        ("make &> kept.md", ["kept.md"]),
        ("echo hi >| kept.md", ["kept.md"]),
        ("echo x | tee kept.md", ["kept.md"]),
        ("echo x | tee -i kept.md old-notes.md new.md", ["kept.md", "old-notes.md"]),
        ("dd if=/dev/zero of=kept.md bs=1 count=1", ["kept.md"]),
        ("truncate -s 0 kept.md", ["kept.md"]),
        ("install -m 644 dir/a.txt kept.md", ["kept.md"]),
        ("cd dir && cp ../kept.md a.txt", ["a.txt"]),
        ("bash -c 'cat x > kept.md'", ["kept.md"]),
    ])
    func whatALineReplaces(_ command: String, _ expected: [String]) {
        #expect(Self.replaces(command) == expected, "\(command)")
        #expect(Self.deletes(command) == nil, "replacing isn't deleting: \(command)")
    }

    @Test(arguments: [
        "echo hi >> kept.md", "echo x | tee -a kept.md", "sed -i '' s/a/b/ kept.md", "echo hi > new.md", "cp kept.md new.md",
        "dd if=a.img of=kept.md conv=notrunc", "truncate -s 0 new.md", "install -d newdir", "make 2>&1", "make > /dev/null",
        "echo hi >&2", "cp -n kept.md old-notes.md", "mv kept.md new-name.md", "mv -n kept.md old-notes.md",
    ])
    func editsInPlaceAndNewFilesAreLeftAlone(_ command: String) {
        #expect(KoreDeleteGuard.check(command, cwd: Self.folder) == nil, "\(command)")
    }

    @Test func theCardSaysReplacesAndBothKindsInOneLine() {
        #expect(KoreDeleteGuard.line(KoreDeleteGuard.Found(replaces: ["kept.md"])) == "Replaces kept.md")
        #expect(KoreDeleteGuard.line(KoreDeleteGuard.Found(deletes: ["old"], replaces: ["kept.md", "./b"])) == "Deletes old; replaces kept.md and b")
        let answer = KoreAskList.answer(Self.call("echo hi > kept.md", mode: "bypassPermissions"), passes: [], guardDeletes: true)
        #expect(Self.reason(answer) == "Kore: Replaces kept.md")
        #expect(KoreAskList.answer(Self.call("echo hi >> kept.md", mode: "bypassPermissions"), passes: [], guardDeletes: true) == nil)
    }

    // MARK: Codex's commands and patches

    @Test(arguments: [
        ("/bin/zsh -lc 'rm -rf old old-backup old-notes.md'", ["old", "old-backup", "old-notes.md"]),
        ("bash -lc \"git clean -fdx\"", ["untracked files"]),
        ("sh -c 'cd old && find . -delete'", ["."]),
    ])
    func whatACodexCommandDeletes(_ command: String, _ expected: [String]) {
        #expect(Self.deletes(command) == expected, "\(command)")
    }

    @Test func aPatchsDeleteFileIsADeletion() {
        let patch = "*** Begin Patch\n*** Delete File: old-notes.md\n*** Update File: kept.md\n@@\n-x\n+y\n*** Delete File: old/a.txt\n*** End Patch\n"
        #expect(KoreDeleteGuard.patchDeletes(patch) == ["old-notes.md", "old/a.txt"])
        #expect(KoreDeleteGuard.patchDeletes("*** Begin Patch\n*** Add File: new.md\n+hi\n*** End Patch\n") == nil)
    }

    // MARK: The card's line

    @Test func theLineNamesUpToThree() {
        #expect(KoreDeleteGuard.line(["old/"]) == "Deletes old/")
        #expect(KoreDeleteGuard.line(["./old/", "old-backup/", "'old notes.md'"]) == "Deletes old/, old-backup/ and old notes.md")
        #expect(KoreDeleteGuard.line(["a", "b", "c", "d", "e"]) == "Deletes a, b, c and 2 more")
        #expect(KoreDeleteGuard.line([]) == "Deletes the files it's given")
        #expect(KoreDeleteGuard.line(fromReason: KoreDeleteGuard.reason(["old/"])) == "Deletes old/")
        #expect(KoreDeleteGuard.line(fromReason: "Kore asks you first.") == nil)
    }

    // MARK: The hook

    static func call(_ command: String, mode: String) -> [String: Any] {
        ["tool_name": "Bash", "permission_mode": mode, "cwd": folder, "tool_input": ["command": command]]
    }

    static func reason(_ answer: [String: Any]?) -> String? {
        (answer?["hookSpecificOutput"] as? [String: Any])?["permissionDecisionReason"] as? String
    }

    @Test(arguments: ["default", "acceptEdits", "auto", "bypassPermissions", "plan"])
    func guardedTheHookAsksInEveryMode(_ mode: String) {
        let answer = KoreAskList.answer(Self.call("rm -rf old/ old-notes.md", mode: mode), passes: [], guardDeletes: true)
        #expect((answer?["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String == "ask")
        #expect(Self.reason(answer) == "Kore: Deletes old/ and old-notes.md")
    }

    @Test func unguardedOrNotADeletionItSaysNothing() {
        #expect(KoreAskList.answer(Self.call("rm -rf old/", mode: "default"), passes: [], guardDeletes: false) == nil, "the owner's own chat")
        #expect(KoreAskList.answer(Self.call("ls old", mode: "default"), passes: [], guardDeletes: true) == nil)
        var write = Self.call("rm x", mode: "default")
        write["tool_name"] = "Write"
        #expect(KoreAskList.answer(write, passes: [], guardDeletes: true) == nil)
    }

    @Test func aRunOncePassStillAnswersFirst() {
        let now = Date()
        let pass = KoreAskList.Pass(command: "rm -rf old/", cwd: Self.folder, until: now.addingTimeInterval(60))
        let answer = KoreAskList.answer(Self.call("rm -rf old/", mode: "auto"), passes: [pass], guardDeletes: true, now: now)
        #expect(Self.reason(answer) == KoreAskList.passReason)
    }
}
