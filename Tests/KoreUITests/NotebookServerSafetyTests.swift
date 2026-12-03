import Darwin
import Foundation
import Testing

@testable import KoreUI
@testable import src

/// Kore's Jupyter server keeps to what a notebook needs (file audit L5, L15): its token is never
/// in its arguments (a 0600 config only while it starts), its root holds links to the open
/// notebooks' folders only, plain http off this Mac and the tailnet gets one warning line, and
/// a notebook starts no kernel until the owner runs a cell or picks one.
@MainActor
@Suite("Notebook server safety")
struct NotebookServerSafetyTests {
    func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func theTokenIsInThe0600ConfigOnlyWhileTheServerStarts() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("jupyter_server_config.json")
        try JupyterServer.writePrivate(Data(JupyterServer.config(token: "dummy-token").utf8), to: file)
        var st = stat()
        #expect(stat(file.path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        let with = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect((with?["IdentityProvider"] as? [String: String])?["token"] == "dummy-token")
        #expect((with?["ServerApp"] as? [String: Any])?["terminals_enabled"] as? Bool == false)
        try JupyterServer.writePrivate(Data(JupyterServer.config(token: nil).utf8), to: file)
        let without = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(without?["IdentityProvider"] == nil && without?["ServerApp"] != nil)
        #expect(stat(file.path, &st) == 0 && st.st_mode & 0o777 == 0o600)
    }

    @Test func eachNotebookFolderGetsOneLinkInTheRootAndMapsBack() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let a = dir.appendingPathComponent("My Project/.hidden ✓")
        let b = dir.appendingPathComponent("other/.hidden ✓")
        let pa = JupyterServer.sessionPath(for: a.appendingPathComponent("train.ipynb"), root: root)
        let pa2 = JupyterServer.sessionPath(for: a.appendingPathComponent("eval.ipynb"), root: root)
        let pb = JupyterServer.sessionPath(for: b.appendingPathComponent("train.ipynb"), root: root)
        #expect(pa.hasPrefix("hidden__-") && pa.hasSuffix("/train.ipynb"), "\(pa)")
        #expect(pa.split(separator: "/")[0] == pa2.split(separator: "/")[0])  // one link per folder
        #expect(pa.split(separator: "/")[0] != pb.split(separator: "/")[0])   // same name, other folder
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
        #expect(JupyterServer.notebookPath(pa, root: root) == a.path + "/train.ipynb")
        #expect(JupyterServer.notebookPath(pb, root: root) == b.path + "/train.ipynb")
        #expect(JupyterServer.notebookPath("nowhere/x.ipynb", root: root) == nil)
        // A link left pointing elsewhere is pointed back.
        let link = root.appendingPathComponent(String(pa.split(separator: "/")[0])).path
        unlink(link)
        symlink("/", link)
        _ = JupyterServer.sessionPath(for: a.appendingPathComponent("train.ipynb"), root: root)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == a.path)
    }

    @Test func aRestrictedFoldersLinkPointsAtKoresScratch() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("root")
        let scratchFolder = dir.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = dir.appendingPathComponent("repo")
        let trusted = JupyterServer.sessionPath(for: repo.appendingPathComponent("a.ipynb"), root: root)
        let restricted = JupyterServer.sessionPath(for: repo.appendingPathComponent("a.ipynb"), root: root, cwd: scratchFolder.path)
        #expect(trusted != restricted && restricted.hasSuffix("-r/a.ipynb") || restricted.contains("-r/"))
        let link = root.appendingPathComponent(String(restricted.split(separator: "/")[0])).path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == scratchFolder.path)
        #expect(JupyterServer.notebookPath(trusted, root: root) == repo.path + "/a.ipynb")
    }

    @Test(arguments: [
        ("https://jupyter.example.com/", false), ("http://127.0.0.1:8888", false), ("localhost:8888", false),
        ("http://[::1]:8888/", false), ("100.101.102.103:8888", false), ("http://[fd7a:115c:a1e0::5]:8888", false),
        ("http://mybox.tail1234.ts.net:8888/lab?token=dummy", false),
        ("192.168.1.5:8888", true), ("http://8.8.8.8:8888", true), ("100.128.0.1:8888", true), ("http://[2001:db8::1]:8888", true),
    ])
    func plainHttpOffThisMacAndTheTailnetGetsOneLine(_ address: String, _ warned: Bool) async {
        let line = await FakeNotebookEngine().warning(connecting: address)
        #expect((line != nil) == warned, "\(address): \(line ?? "nil")")
        if let line { #expect(line.hasPrefix("Plain http to ") && !line.contains("\n") && !line.contains("dummy")) }
    }

    @Test func aNameIsPrivateOnlyWhenAllItsAddressesAre() {
        #expect(JupyterAddress.isPrivate(host: "mybox", addresses: [[100, 64, 0, 7]]))
        #expect(!JupyterAddress.isPrivate(host: "mybox", addresses: [[100, 64, 0, 7], [192, 168, 1, 7]]))
        #expect(!JupyterAddress.isPrivate(host: "nowhere", addresses: []))
        #expect(JupyterAddress.isPrivate(host: "x", addresses: [Array(repeating: 0, count: 10) + [0xFF, 0xFF, 127, 0, 0, 1]]))
    }

    /// L15: a kernel starts in the notebook's folder, so it runs only once the owner asks:
    /// opening a notebook and its picker start nothing; a run does.
    @Test func aNotebookStartsNoKernelUntilTheOwnerRunsACell() async {
        let engine = FakeNotebookEngine()
        let was = NotebookKernels.engine
        NotebookKernels.engine = { engine }
        defer { NotebookKernels.engine = was }
        let e = NotebookEditorTests.editor([(.code, "import json")])
        await e.loadKernels()
        e.pickerOpen = true
        for _ in 0..<200 { await Task.yield() }
        #expect(engine.open.isEmpty)
        e.run([e.cells[0].id])
        await NotebookEditorTests.settle { !engine.open.isEmpty }
        #expect(engine.open.count == 1)
    }
}
