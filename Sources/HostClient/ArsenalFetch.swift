import Foundation
import KoreCore
import LinkProtocol

package enum ArsenalFetch {
    package static let cap = FetchRules.cap
    package static let inbox = FetchRules.inbox

    package enum Refusal: Error, Equatable, Sendable {
        case secret(String)
        case outside(String, device: String)
        case otherDevice
        case noDevice(String)
        case missing(String)
        case folder(String)
        case tooBig(String, bytes: Int64)
        case failed(String)

        package var line: String {
            switch self {
            case .secret(let name): "\(name) looks like a secret"
            case .outside(let path, let device): "\(path) is outside \(device)'s open folders"
            case .otherDevice: "a file on another device needs Arsenal's Device tier"
            case .noDevice(let name): "no open box is named \(name)"
            case .missing(let path): "\(path) isn't there"
            case .folder(let path): "\(path) is a folder: fetch takes one file"
            case .tooBig(let name, let bytes): "\(name) is \(bytes / 1_048_576) MB: \(ArsenalFetch.cap / 1_048_576) MB at most"
            case .failed(let why): why
            }
        }
    }

    package static func secret(_ path: String) -> Bool { FetchRules.secret(path) }

    package static func normalized(_ path: String) -> String { FetchRules.normalized(path) }

    package static func real(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL.path
    }

    package static func place(_ given: String, base: FilePlace, names: [String: String]) -> Result<FilePlace, Refusal> {
        let given = given.trimmingCharacters(in: .whitespaces)
        if let colon = given.firstIndex(of: ":"), !given[..<colon].contains("/"), given.index(after: colon) < given.endIndex {
            let device = String(given[..<colon])
            let path = String(given[given.index(after: colon)...])
            if ["mac", "this mac", "localhost"].contains(device.lowercased()) { return .success(.mac(path)) }
            guard let alias = names[device] ?? names[device.lowercased()] else { return .failure(.noDevice(device)) }
            return .success(.box(alias: alias, path: path))
        }
        if given.hasPrefix("/") || given.hasPrefix("~") { return .success(base.with(given)) }
        return .success(base.child(given))
    }

    @MainActor
    package static func run(
        _ source: FilePlace, roots: [String], into inbox: FilePlace, boxes: [String: CarryBox], acrossDevices: Bool = false
    ) async -> Result<FilePlace, Refusal> {
        let shown = source.path
        if secret(shown) { return .failure(.secret(source.name)) }
        if source.alias != inbox.alias, !acrossDevices { return .failure(.otherDevice) }
        let path: String
        switch source {
        case .mac(let given):
            path = real(given)
            guard roots.map(real).contains(where: { LinkFiles.inside(path, $0) }) else { return .failure(.outside(shown, device: source.device)) }
        case .box(_, let given):
            path = normalized(given)
            guard roots.map(normalized).contains(where: { LinkFiles.inside(path, $0) }) else { return .failure(.outside(shown, device: source.device)) }
        }
        let place = source.with(path)
        if secret(path) { return .failure(.secret(place.name)) }
        let count: CarryCount?
        switch place {
        case .mac(let path): count = CarryCount.mac(path)
        case .box(let alias, let path):
            guard let box = boxes[alias] else { return .failure(.failed("\(source.device) can't be reached now")) }
            count = try? await box.files.count(path).get()
        }
        guard let count else { return .failure(.missing(shown)) }
        if count.dir { return .failure(.folder(shown)) }
        if count.bytes > cap { return .failure(.tooBig(place.name, bytes: count.bytes)) }
        let taken = await ready(inbox, boxes: boxes)
        let name = CopyNames.free(place.name, duplicate: false) { taken.contains($0.lowercased()) }
        let carry = FileCarry(items: [CarryItem(source: place, name: name)], into: inbox, move: false, boxes: boxes)
        let outcome = await carry.run()
        if let failure = outcome.failure { return .failure(.failed(failure)) }
        return .success(outcome.landed.first ?? inbox.child(name))
    }

    @MainActor
    private static func ready(_ inbox: FilePlace, boxes: [String: CarryBox]) async -> Set<String> {
        switch inbox {
        case .mac(let path):
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return Set(((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { $0.lowercased() })
        case .box(let alias, let path):
            guard let files = boxes[alias]?.files else { return [] }
            _ = await files.create(inbox.parent.path, folder: true)
            _ = await files.create(path, folder: true)
            guard case .success(let listing) = await files.list(path, hidden: true) else { return [] }
            return Set(listing.entries.map { $0.name.lowercased() })
        }
    }
}
