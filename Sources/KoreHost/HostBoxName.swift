import Foundation
import KoreTrust

/// The owner's name for this box (S5, `BoxName`): an owner Mac sends it with its pushes, the box
/// keeps it (`name.json`) and says it: in every welcome, and as `box.named` to each link up when
/// it changes. A phone keeps it in the box's record, so it shows while the Mac is away.
extension HostDaemon {
    private struct Kept: Codable {
        var name: String
        var by: UUID
        var at: Date
    }

    /// The kept name; nil before any Mac sent one, or when the file isn't readable.
    static func keptName(_ paths: HostPaths) -> String? {
        guard let data = try? Data(contentsOf: paths.boxName), let kept = try? TrustJSON.decoder().decode(Kept.self, from: data) else { return nil }
        return BoxName.clean(kept.name)
    }

    /// An owner Mac's push named this box (`DevicesWire.Set.name`): a new name is kept, journaled
    /// and told to every link up. None (an older Mac) or the same one changes nothing.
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
