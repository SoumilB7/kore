import Foundation
import HostClient
import KoreCore
import LinkProtocol
import UniformTypeIdentifiers
import src

@MainActor
package enum DraftPictures {
    private static var known: [Attachment.ID: DraftFile] = [:]
    private static var others: Set<Attachment.ID> = []

    package static func carries(_ attachment: Attachment) -> Bool {
        attachment.kind == .image && attachment.url.map { BoxFileRef.path($0) == nil } == true
    }

    package static func files(_ attachments: [Attachment]) -> [DraftFile] { pictures(attachments).map(\.file) }

    package static func pictures(_ attachments: [Attachment]) -> [(file: DraftFile, url: URL)] {
        var seen = Set<String>()
        var made: [(file: DraftFile, url: URL)] = []
        for attachment in attachments where made.count < DraftFile.most {
            guard let file = file(attachment), let url = attachment.url, seen.insert(file.sha256).inserted else { continue }
            made.append((file, url))
        }
        return made
    }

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

    package static func named(_ ref: String, in attachments: [Attachment]) -> Attachment? {
        guard let sha = DraftFile.sha(ofRef: ref) else { return nil }
        return attachments.first { carries($0) && file($0)?.sha256 == sha }
    }

    package static func taken(_ files: [DraftFile], into attachments: [Attachment], fetched: (DraftFile) -> URL?) -> [Attachment]? {
        let held = Dictionary(attachments.compactMap { a in file(a).map { ($0.sha256, a) } }, uniquingKeysWith: { first, _ in first })
        var pictures: [Attachment] = []
        for wanted in files {
            if let attachment = held[wanted.sha256] {
                pictures.append(attachment)
            } else if let url = fetched(wanted) {
                let attachment = Attachment(url: url)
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
