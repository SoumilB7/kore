import Foundation
import KoreTrust

extension HostDaemon {
    private struct Kept: Codable {
        var name: String
        var by: UUID
        var at: Date
    }

    static func keptName(_ paths: HostPaths) -> String? {
        guard let data = try? Data(contentsOf: paths.boxName), let kept = try? TrustJSON.decoder().decode(Kept.self, from: data) else { return nil }
        return BoxName.clean(kept.name)
    }

    func named(_ name: String?, by mac: UUID) {
        guard let name = BoxName.clean(name), name != ownerName else { return }
        do {
            try PrivateFile.write(try TrustJSON.encoder().encode(Kept(name: name, by: mac, at: now())), to: paths.boxName)
        } catch {
            return HostJournal.note("box name unsaved", ["error": "\(error)"])
        }
        ownerName = name
        deviceName = name
        HostJournal.audit("box named", ["by": mac.uuidString.lowercased()])
        let told = DevicesWire.encode(BoxName.Told(name: name))
        for connection in connections where connection.proven { connection.sendRaw(told) }
    }
}
