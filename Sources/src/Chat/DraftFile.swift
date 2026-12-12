import Foundation

package struct DraftFile: Codable, Sendable, Equatable, Hashable {
    package var sha256: String
    package var name: String
    package var mime: String
    package var size: Int
    package var blob: String?

    package init(sha256: String, name: String, mime: String, size: Int, blob: String? = nil) {
        self.sha256 = sha256
        self.name = name
        self.mime = mime
        self.size = size
        self.blob = blob
    }

    package var shown: DraftFile { DraftFile(sha256: sha256, name: name, mime: mime, size: size) }

    package static let cap = "draftFiles"

    package static let most = 10
    package static let sizeMax = 12 * 1024 * 1024
    package static let nameMax = 200

    package static func ref(_ sha256: String) -> String { refPrefix + sha256 }
    package static let refPrefix = "draft:"
    package static func sha(ofRef ref: String) -> String? {
        guard ref.hasPrefix(refPrefix) else { return nil }
        let sha = String(ref.dropFirst(refPrefix.count))
        return validSha(sha) ? sha : nil
    }

    package static func validSha(_ sha: String) -> Bool { sha.utf8.count == 64 && sha.allSatisfy { $0.isHexDigit && !$0.isUppercase } }

    package static func refusal(_ files: [DraftFile]) -> String? {
        guard files.count <= most else { return "A draft holds at most \(most) pictures." }
        guard Set(files.map(\.sha256)).count == files.count else { return "A picture is in the draft twice." }
        for file in files {
            guard validSha(file.sha256) else { return "A bad SHA-256." }
            guard file.mime.lowercased().hasPrefix("image/") else { return "Only pictures go in a shared draft." }
            guard file.size > 0, file.size <= sizeMax else { return "Pictures can be at most 12 MB." }
            guard !file.name.isEmpty, file.name.utf8.count <= nameMax, !file.name.contains("/") else { return "A bad file name." }
        }
        return nil
    }
}
