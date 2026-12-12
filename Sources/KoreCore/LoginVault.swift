import Foundation

package enum LoginVault {
    package struct Place: Sendable, Equatable, Hashable {
        package let cli: String
        package let folder: URL?
        package init(cli: String, folder: URL?) { (self.cli, self.folder) = (cli, folder) }
    }

    package static let store = HostSetting<any LoginVaultStore>(FileLoginVault())

    package static func file(_ place: Place, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let folder = place.folder ?? home.appendingPathComponent(place.cli == "codex" ? ".codex" : ".claude", isDirectory: true)
        return folder.appendingPathComponent(place.cli == "codex" ? "auth.json" : ".credentials.json")
    }

    package static func writePrivate(_ data: Data, to url: URL) throws { try SecretFile.write(data, to: url) }
}

package protocol LoginVaultStore: Sendable {
    func read(_ place: LoginVault.Place, prompt: Bool) throws -> Data?
    func write(_ data: Data, _ place: LoginVault.Place) throws
    func delete(_ place: LoginVault.Place) throws
}

package struct FileLoginVault: LoginVaultStore {
    package init() {}

    package func read(_ place: LoginVault.Place, prompt: Bool) throws -> Data? {
        let url = LoginVault.file(place)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    package func write(_ data: Data, _ place: LoginVault.Place) throws {
        try LoginVault.writePrivate(data, to: LoginVault.file(place))
    }

    package func delete(_ place: LoginVault.Place) throws {
        let url = LoginVault.file(place)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

package final class MemoryLoginVault: LoginVaultStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LoginVault.Place: Data] = [:]
    var denyPrompts = false
    var denySilent = false

    private var readPlaces: [LoginVault.Place] = []

    package init() {}

    package func reads(_ cli: String? = nil) -> Int { lock.withLock { readPlaces.filter { cli == nil || $0.cli == cli }.count } }

    package func read(_ place: LoginVault.Place, prompt: Bool) throws -> Data? {
        try lock.withLock {
            readPlaces.append(place)
            if (prompt && denyPrompts) || (!prompt && denySilent) { throw LoginMove.Failure.keychainDenied }
            return items[place]
        }
    }

    package func write(_ data: Data, _ place: LoginVault.Place) throws { lock.withLock { items[place] = data } }

    package func delete(_ place: LoginVault.Place) throws { _ = lock.withLock { items.removeValue(forKey: place) } }

    package func set(_ data: Data?, _ place: LoginVault.Place) { lock.withLock { items[place] = data } }

    package func held(_ place: LoginVault.Place) -> Data? { lock.withLock { items[place] } }

    package func removeAll() { lock.withLock { items = [:] } }
}
