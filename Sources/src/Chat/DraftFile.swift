import Foundation

/// 0.3.14 (D5): a picture in a chat's shared draft, named by its bytes' SHA-256, so each one
/// crosses the link once: a device that already holds those bytes is never sent them again.
/// `blob` goes only with a change, for a file the receiver doesn't hold yet (an upload's id);
/// what a chat's controls show never carries one.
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

    /// As a chat's controls show it: no upload id.
    package var shown: DraftFile { DraftFile(sha256: sha256, name: name, mime: mime, size: size) }

    /// In a welcome's caps: this device keeps a draft's pictures (`chat.setDraft`'s `files`, without
    /// `text` changing only them). A phone says pictures only to one that does.
    package static let cap = "draftFiles"

    /// The most pictures one draft carries, each at most 12 MB (an upload's cap).
    package static let most = 10
    package static let sizeMax = 12 * 1024 * 1024
    package static let nameMax = 200

    /// `blob.get`'s and `chat.send`'s name for one (`draft:<sha256>`).
    package static func ref(_ sha256: String) -> String { refPrefix + sha256 }
    package static let refPrefix = "draft:"
    /// The SHA-256 a `draft:` ref names, else nil.
    package static func sha(ofRef ref: String) -> String? {
        guard ref.hasPrefix(refPrefix) else { return nil }
        let sha = String(ref.dropFirst(refPrefix.count))
        return validSha(sha) ? sha : nil
    }

    package static func validSha(_ sha: String) -> Bool { sha.utf8.count == 64 && sha.allSatisfy { $0.isHexDigit && !$0.isUppercase } }

    /// Why a list can't be a draft's (nil: it can): at most `most`, pictures only, each named once.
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
