import Foundation
import HostClient
import KoreCore
import LinkProtocol
import UniformTypeIdentifiers
import src

/// 0.3.14 (D5): a composer's pictures as a shared draft names them (`DraftFile`, by their bytes'
/// SHA-256), and another device's list taken into a composer. Each attachment is hashed once, as
/// it's first said (read a megabyte at a time); its other files (text, PDFs) stay on this Mac.
@MainActor
package enum DraftPictures {
    private static var known: [Attachment.ID: DraftFile] = [:]
    /// Attachments looked at and found not to be pictures a draft carries (not looked at again).
    private static var others: Set<Attachment.ID> = []

    /// A picture a shared draft carries: an image file on this Mac (not one only on a box).
    package static func carries(_ attachment: Attachment) -> Bool {
        attachment.kind == .image && attachment.url.map { BoxFileRef.path($0) == nil } == true
    }

    /// The composer's pictures, in order, each once by its bytes, at most `DraftFile.most`.
    package static func files(_ attachments: [Attachment]) -> [DraftFile] { pictures(attachments).map(\.file) }

    /// The same, with where each one is on this Mac (what an upload reads).
    package static func pictures(_ attachments: [Attachment]) -> [(file: DraftFile, url: URL)] {
        var seen = Set<String>()
        var made: [(file: DraftFile, url: URL)] = []
        for attachment in attachments where made.count < DraftFile.most {
            guard let file = file(attachment), let url = attachment.url, seen.insert(file.sha256).inserted else { continue }
            made.append((file, url))
        }
        return made
    }

    /// A picture another device sent, kept as its bytes came (not made again as a PNG): its own
    /// folder under Kore's attachments, by its name.
    package static func save(_ data: Data, as file: DraftFile) -> URL? {
        let folder = Attachments.linkFolder.appendingPathComponent("draft-" + String(file.sha256.prefix(12)), isDirectory: true)
        let url = folder.appendingPathComponent(file.name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url) }
            return url
        } catch {
            return nil
        }
    }

    /// One picture's name: nil for one that isn't a picture's bytes, or is past 12 MB.
    package static func file(_ attachment: Attachment) -> DraftFile? {
        if let file = known[attachment.id] { return file }
        guard carries(attachment), !others.contains(attachment.id) else { return nil }
        guard let url = attachment.url, let size = FileBytes.size(url), size > 0, size <= Int64(DraftFile.sizeMax),
            let head = FileBytes.head(url, 16), LinkUploads.sniff(head) == .image, let sha = FileBytes.sha256(url)
        else {
            if others.count >= 512 { others = [] }
            others.insert(attachment.id)
            return nil
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType.flatMap { $0.hasPrefix("image/") ? $0 : nil } ?? "image/png"
        let file = DraftFile(sha256: sha, name: name(attachment.name), mime: mime, size: Int(size))
        remember(file, attachment.id)
        return file
    }

    /// The composer's picture a `draft:<sha256>` ref names.
    package static func named(_ ref: String, in attachments: [Attachment]) -> Attachment? {
        guard let sha = DraftFile.sha(ofRef: ref) else { return nil }
        return attachments.first { carries($0) && file($0)?.sha256 == sha }
    }

    /// Another device's list taken into a composer: its pictures become `files`, in order (one it
    /// already holds kept as it is), its other files after them. `fetched`: a picture this Mac
    /// didn't hold, now on disk (an upload, or read from the box), else nil: nothing changes then.
    package static func taken(_ files: [DraftFile], into attachments: [Attachment], fetched: (DraftFile) -> URL?) -> [Attachment]? {
        let held = Dictionary(attachments.compactMap { a in file(a).map { ($0.sha256, a) } }, uniquingKeysWith: { first, _ in first })
        var pictures: [Attachment] = []
        for wanted in files {
            if let attachment = held[wanted.sha256] {
                pictures.append(attachment)
            } else if let url = fetched(wanted) {
                let attachment = Attachment(url: url)
                // Named by the bytes that came, checked as they came (an upload's or a read's hash).
                remember(wanted.shown, attachment.id)
                pictures.append(attachment)
            } else {
                return nil
            }
        }
        return pictures + attachments.filter { !carries($0) }
    }

    private static func remember(_ file: DraftFile, _ id: Attachment.ID) {
        if known.count >= 512 { known = [:] }
        known[id] = file
    }

    private static func name(_ name: String) -> String {
        let safe = LinkUploads.safeName(name)
        return safe.utf8.count <= DraftFile.nameMax ? safe : String(safe.suffix(80))
    }
}
