import Foundation
#if canImport(AVFoundation)
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
#endif
import KoreCore

// Never hand video or audio paths to a CLI: Claude hung mid-turn trying to read a screen recording.
package struct AttachedMedia: Sendable {
    package let note: String
    package let frames: [URL]

    static let maxFrames = 8
    static let secondsPerFrame = 3.0

    package static func kind(of url: URL) -> (video: Bool, audio: Bool) {
        #if canImport(AVFoundation)
        guard !url.hasDirectoryPath, let type = UTType(filenameExtension: url.pathExtension) else { return (false, false) }
        return (type.conforms(to: .movie), !type.conforms(to: .movie) && type.conforms(to: .audio))
        #else
        return (false, false)
        #endif
    }

    package static func read(_ files: [Attachments.File]) async -> [URL: AttachedMedia] {
        var media: [URL: AttachedMedia] = [:]
        for file in files where file.kind == .other {
            let kind = kind(of: file.url)
            guard kind.video || kind.audio else { continue }
            media[file.url] = await read(file.url, video: kind.video)
        }
        return media
    }

    #if canImport(AVFoundation)
    package static func read(_ url: URL, video: Bool) async -> AttachedMedia {
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration).seconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let length = seconds.map(Self.clock)
        guard video else { return AttachedMedia(note: "[audio: \(url.path)" + (length.map { ", \($0)" } ?? "") + "]", frames: []) }
        var frames: [URL] = []
        if let seconds {
            let count = min(maxFrames, max(1, Int((seconds / secondsPerFrame).rounded(.up))))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: ImageFit.maxSide, height: ImageFit.maxSide)
            let tolerance = CMTime(seconds: min(1, seconds / Double(count) / 2), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-frames/\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<count {
                let time = CMTime(seconds: seconds * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
                guard let (image, _) = try? await generator.image(at: time),
                    let jpeg = Self.jpeg(image, quality: 0.8),
                    let fitted = ImageFit.fit(jpeg, mediaType: "image/jpeg")
                else { continue }
                let file = folder.appendingPathComponent(String(format: "frame-%02d.jpg", index + 1))
                guard (try? fitted.data.write(to: file)) != nil else { continue }
                frames.append(file)
            }
        }
        var parts = ["[video: \(url.path)"]
        if let length { parts.append(length) }
        parts.append(frames.isEmpty ? "no frames could be read" : "\(frames.count) \(frames.count == 1 ? "frame" : "frames") from it attached")
        return AttachedMedia(note: parts.joined(separator: ", ") + "]", frames: frames)
    }

    package static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
    #else
    package static func read(_ url: URL, video: Bool) async -> AttachedMedia {
        AttachedMedia(note: "[\(video ? "video" : "audio"): \(url.path)]", frames: [])
    }
    #endif

    package static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
