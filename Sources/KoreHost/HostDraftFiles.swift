#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import KoreCore
import LinkProtocol
import src

extension HostDaemon {
    var draftsFolder: URL { paths.state.appendingPathComponent("drafts", isDirectory: true) }

    func draftURL(_ sha256: String) -> URL { draftsFolder.appendingPathComponent(sha256) }

    package static let pictureMissing = "A picture wasn't uploaded, or expired. Attach it again."

    func setDraftFiles(_ files: [DraftFile], _ hc: HostChat, mayTake: (String) -> Bool = { _ in true }) -> Result<Bool, LinkUploads.Failure> {
        if let refusal = DraftFile.refusal(files) { return .failure(.init(.invalid, refusal)) }
        for file in files where !FileManager.default.fileExists(atPath: draftURL(file.sha256).path) {
            guard let blob = file.blob, mayTake(blob), let upload = blobs[blob] else { return .failure(.init(.goneBlob, Self.pictureMissing)) }
            if let failure = keepDraftBytes(file, from: upload) { return .failure(failure) }
        }
        let changed = hc.setDraftFiles(files)
        if changed { sweepDrafts() }
        return .success(changed)
    }

    private func keepDraftBytes(_ file: DraftFile, from upload: URL) -> LinkUploads.Failure? {
        guard case .success(let data) = FileBytes.whole(upload, cap: DraftFile.sizeMax) else { return .init(.goneBlob, Self.pictureMissing) }
        guard data.count == file.size, LinkUploads.hex(SHA256.hash(data: data)) == file.sha256 else {
            return .init(.badHash, "The picture's SHA-256 doesn't match.")
        }
        guard LinkUploads.sniff(data) == .image else { return .init(.badType, "Only pictures go in a shared draft.") }
        do {
            try HostPaths.privateFile(data, to: draftURL(file.sha256))
        } catch {
            return .init(.busy, "The box couldn't keep the picture.")
        }
        return nil
    }

    func draftUpload(_ ref: String, _ hc: HostChat) -> URL? {
        guard let file = hc.draftFile(ref), case .success(let data) = FileBytes.whole(draftURL(file.sha256), cap: DraftFile.sizeMax),
            let blob = keep(data, name: file.name)
        else { return nil }
        return blobs[blob]
    }

    func sweepDrafts() {
        let held = Set((chats + closedChats).flatMap { $0.record.draftFiles ?? [] }.map(\.sha256))
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: draftsFolder.path)) ?? []
        for name in kept where !held.contains(name) {
            try? FileManager.default.removeItem(at: draftURL(name))
        }
    }
}
