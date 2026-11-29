import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// "Restore files too" for a box's chat: the Mac's chat asks the box (`restoreFiles`), and the box
/// plans and restores with its own copies, in its own folder, by the same rules. Only a client with
/// full control may: a phone sees the offer, never restores.
extension StreamTests {
    private func cutTurn(in folder: URL) throws -> (FileHistory, URL) {
        let file = folder.appendingPathComponent("notes.txt")
        try Data("as it was\n".utf8).write(to: file)
        let history = FileHistory(session: "box-" + UUID().uuidString, base: folder.deletingLastPathComponent().appendingPathComponent("history-\(UUID().uuidString.prefix(6))"))
        let before = try #require(history.keep(Data("as it was\n".utf8)))
        try Data("the cut turn's\n".utf8).write(to: file)
        history.append(TurnFileRecord(key: "t1", message: "m1", at: .now, files: [.init(path: FileRestore.real(file.path), before: .kept(before), after: FileRestore.hash(file.path))]))
        #expect(history.cut(message: "m1"))
        return (history, file)
    }

    @Test func aBoxPlansAndRestoresItsOwnFilesForAFullClient() async throws {
        let backend = StreamStandIn()
        let (rig, grant, hc) = try rig(backend)
        defer { rig.finish() }
        let (history, file) = try cutTurn(in: rig.folder)
        defer { history.drop() }
        let trash = rig.folder.deletingLastPathComponent().appendingPathComponent("trash-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        backend.restoreHistory = history
        backend.restoreFolder = rig.folder
        backend.restoreTrash = { try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent)) }
        let client = try await StreamClient(rig, grant: grant)
        client.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { backend.calls.contains("start") }

        // The plan over the link, as the Mac's chat reads it for its popup: nothing done yet.
        let plan = try await client.call(hc.id, .restoreFiles(apply: false))
        #expect(plan.ok && plan.value?.restore?.items == [.init(path: FileRestore.real(file.path), kind: .changed)])
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == "the cut turn's\n")
        // Restored on the box, the replaced file in its Trash.
        let done = try await client.call(hc.id, .restoreFiles(apply: true))
        #expect(done.ok && done.value?.restore?.items.count == 1 && done.value?.restore?.skipped.isEmpty == true)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == "as it was\n")
        #expect(String(decoding: try Data(contentsOf: trash.appendingPathComponent("notes.txt")), as: UTF8.self) == "the cut turn's\n")
        // Used up: nothing more to restore.
        let again = try await client.call(hc.id, .restoreFiles(apply: false))
        #expect(again.ok && again.value?.restore == nil)
    }

    @Test func aPhoneOrActClientCantRestore() async throws {
        let backend = StreamStandIn()
        let (rig, grant, hc) = try rig(backend, control: .act)
        defer { rig.finish() }
        let (history, file) = try cutTurn(in: rig.folder)
        defer { history.drop() }
        backend.restoreHistory = history
        backend.restoreFolder = rig.folder
        let client = try await StreamClient(rig, grant: grant)
        // Refused before any chat sees it (`LinkClient`: no full control, no chat calls).
        client.send(ChatCall(id: "r1", chatId: hc.id, command: .restoreFiles(apply: true)))
        try await until {
            client.frames.contains { (try? JSONDecoder().decode(ChatCallResult.self, from: $0))?.code == .deniedControl }
        }
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == "the cut turn's\n")
    }
}
