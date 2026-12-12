import Foundation
@testable import KoreHost

extension HostDaemon {
    @MainActor static func forTest(paths: HostPaths) -> HostDaemon {
        let host = HostDaemon(paths: paths)
        host.services.modelScope = paths.state.path
        host.sessionEnv["PATH"] = FakeGh.path(host.sessionEnv["PATH"])
        host.callerChat = { [weak host] _, ask in
            guard let chat = host?.chat(ask.chatId)?.chat, HostDaemon.same(chat.agentPass, ask.pass) else { return nil }
            return chat.id.uuidString
        }
        return host
    }
}

enum FakeGh {
    static let folder: URL = {
        let folder = URL(fileURLWithPath: "/tmp/kore-fake-gh-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let gh = folder.appendingPathComponent("gh")
        try? Data("#!/bin/sh\necho \"$*\" >> '\(folder.path)/calls'\nexit 1\n".utf8).write(to: gh)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        atexit { _ = try? FileManager.default.removeItem(atPath: "/tmp/kore-fake-gh-\(getpid())") }
        return folder
    }()

    static func path(_ path: String?) -> String { folder.path + ":" + (path ?? "/usr/bin:/bin") }

    static var calls: [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}
