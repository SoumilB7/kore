import Foundation
import HostClient
import LinkProtocol
import Testing

@testable import src

extension ChatCopyClientTests {
    @Test(arguments: ["claude", "codex"])
    func aRetryAfterTheAnswerWasLostEndsInTheSameChat(_ provider: String) async throws {
        let drop = DropLink()
        let (b, m) = (try await box(drop: drop), try mac())
        defer { b.finish(); m.finish() }
        let folder = try m.folder("app"), files = Files(provider: provider)
        try write(files.text(SessionFiles.real(folder), Self.session), files.file(m.env, folder, Self.session))
        drop.at = .answerOf("chat.adoptCopy", phase: "commit")
        drop.stays = true
        var copies = m.copies
        copies.patience = .milliseconds(150)
        let session = SessionCopy.newId()
        let source = CopySource(end: .mac(folder), id: Self.session, provider: provider, title: "Repos")
        let lost = await copies.copy(source, to: b.end, as: session)
        #expect((try? lost.get()) == nil && b.rig.host.chats.count == 1)
        drop.stays = false
        b.connection.retry()
        #expect(await until { b.connection.isOnline && b.connection.chats.values.contains { $0.sessionId == session } })
        let again = try await m.copies.copy(source, to: b.end, as: session).get()
        #expect(b.rig.host.chats.count == 1 && again.chatId == b.rig.host.chats.first?.id)
    }
}
