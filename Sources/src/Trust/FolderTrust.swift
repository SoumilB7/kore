import Foundation
import KoreCore
import Observation

@MainActor @Observable
package final class FolderTrust {
    package enum State: String, Codable, Sendable { case trusted, restricted }

    private struct Record: Codable {
        var version = 1
        var folders: [String: State] = [:]
        var boxes: [String: [String: State]] = [:]
        var seededBoxes: [String] = []
    }

    @ObservationIgnored package let file: URL
    @ObservationIgnored private let undecided: State
    private var record: Record
    @ObservationIgnored package private(set) var isNew: Bool
    @ObservationIgnored package var changed: ((_ box: String?, _ folder: String, _ state: State) -> Void)?

    package init(file: URL, undecided: State = .restricted) {
        self.file = file
        self.undecided = undecided
        if let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(Record.self, from: data) {
            self.record = record
            isNew = false
        } else {
            record = Record()
            isNew = !FileManager.default.fileExists(atPath: file.path)
        }
    }

    package static var shared = FolderTrust(file: KoreFolders.support.appendingPathComponent("folder-trust.json"))

    package static func key(_ folder: URL) -> String {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    package func state(_ folder: URL) -> State? { record.folders[Self.key(folder)] }

    package func state(box: String, folder: String) -> State? { record.boxes[box]?[Self.boxKey(folder)] }

    package func isRestricted(_ folder: URL) -> Bool { (state(folder) ?? undecided) == .restricted }

    package func isRestricted(box: String, folder: String) -> Bool { (state(box: box, folder: folder) ?? undecided) == .restricted }

    package func isRestricted(containing url: URL) -> Bool {
        var path = Self.key(url)
        while true {
            if let state = record.folders[path] { return state == .restricted }
            guard path != "/", let cut = path.lastIndex(of: "/") else { return undecided == .restricted }
            path = cut == path.startIndex ? "/" : String(path[..<cut])
        }
    }

    package func set(_ folder: URL, _ state: State) {
        let key = Self.key(folder)
        guard record.folders[key] != state else { return }
        record.folders[key] = state
        save()
        changed?(nil, key, state)
    }

    package func set(box: String, folder: String, _ state: State) {
        let key = Self.boxKey(folder)
        guard record.boxes[box]?[key] != state else { return }
        record.boxes[box, default: [:]][key] = state
        save()
        changed?(box, key, state)
    }

    package func seed(_ folders: [URL]) {
        guard isNew else { return }
        isNew = false
        for folder in folders { record.folders[Self.key(folder)] = record.folders[Self.key(folder)] ?? .trusted }
        save()
    }

    package func seed(box: String, folders: [String]) {
        guard !record.seededBoxes.contains(box) else { return }
        record.seededBoxes.append(box)
        for folder in folders { record.boxes[box, default: [:]][Self.boxKey(folder)] = record.boxes[box]?[Self.boxKey(folder)] ?? .trusted }
        save()
    }

    private static func boxKey(_ folder: String) -> String {
        folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? SecretFile.write(data, to: file)
    }
}
