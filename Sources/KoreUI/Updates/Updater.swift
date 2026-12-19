import Foundation
import HostClient
import KoreCore
import Observation

@MainActor @Observable
package final class Updater {
    package static let shared = Updater()
    nonisolated package static let repo = "SoumilB7/kore"

    package enum State: Equatable {
        case current
        case available(String)
        case installing(String, since: Date)
        case failed(String, String)
    }

    package private(set) var state = State.current
    @ObservationIgnored package var storyInstaller: (@Sendable () async -> String)?
    @ObservationIgnored private var checking = false

    package var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    package func windowOpened() {
        guard !checking, Bundle.main.bundleURL.pathExtension == "app", !KoreFolders.isDev, StorylineSeams.backend == nil else { return }
        if case .current = state, let failed = Self.takeFailure(in: KoreFolders.support) { state = failed }
        checking = true
        Task {
            defer { checking = false }
            await check()
        }
    }

    private func check() async {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else { return }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let latest = Self.tag(data)
        else { return }
        BoxUpdates.shared.latest = latest
        if let next = Self.state(after: state, latest: latest, version: version) { state = next }
    }

    nonisolated static func state(after state: State, latest: String, version: String) -> State? {
        switch state {
        case .installing: nil
        case .failed(let tried, _) where tried == latest: nil
        default: newer(latest, than: version) ? .available(latest) : .current
        }
    }

    nonisolated static func takeFailure(in folder: URL) -> State? {
        let file = folder.appendingPathComponent("update-failed")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file)
        let parts = text.trimmingCharacters(in: .newlines).split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return .failed(parts[0], parts[1])
    }

    nonisolated static func tag(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, !tag.isEmpty else { return nil }
        return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    nonisolated static func newer(_ a: String, than b: String) -> Bool { ReleaseManifest.newer(a, than: b) }

    package func storySet(_ state: State) { self.state = state }

    package func install() {
        let version: String
        switch state {
        case .available(let latest), .failed(let latest, _): version = latest
        case .current, .installing: return
        }
        state = .installing(version, since: Date())
        let story = storyInstaller
        Task.detached {
            let failure = if let story { await story() } else { Self.runInstaller(version) }
            await MainActor.run { self.state = .failed(version, failure) }
        }
    }

    nonisolated static func installLine(_ version: String) -> String {
        let pinned = !version.isEmpty && version.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") } ? " -s -- v\(version)" : ""
        return "set -o pipefail; curl -fsSL https://raw.githubusercontent.com/\(repo)/main/install.sh | bash" + pinned
    }

    nonisolated private static func runInstaller(_ version: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", installLine(version)]
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("kore-update-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        guard let handle = try? FileHandle(forWritingTo: log) else { return "couldn't start the update" }
        process.standardOutput = handle
        process.standardError = handle
        do { try process.run() } catch { return "couldn't start the update" }
        process.waitUntilExit()
        try? handle.close()
        let said = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let last = said.split(whereSeparator: \.isNewline).last { $0.hasPrefix("✗ ") }
        return last.map { String($0.dropFirst(2)) } ?? "the update didn't finish"
    }
}
