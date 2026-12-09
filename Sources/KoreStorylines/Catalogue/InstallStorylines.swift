import Foundation
import KoreCore
import KoreUI

final class InstallMissingCLI: Storyline {
    override class var tags: Set<Tag> { [.chat] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let provider = variant.provider ?? "claude"
        let other = provider == "claude" ? "codex" : "claude"
        let card = StoryID.NewTab.install
        return [
            FakeMac(provider, installer: FakeMac.succeeds),
            UseScript(CLIScript(turns: [CLIScript.reply("OK")])),
            OpenFolder(),
            FakeMac.readStatus(provider, other),
            WaitForElement(.id(StoryID.NewTab.missing(provider))),
            ExpectElement(.id(StoryID.NewTab.missing(other)), .absent),
            ExpectElement(.id(card), .absent),
            Snapshot("install-missing"),
            Press(.id(StoryID.NewTab.provider(provider))),
            WaitForElement(.id(card)),
            Expect("the card offering to install", found: { _ in CLIInstalls.shared.storyState }) { _ in CLIInstalls.shared.storyState == "offer" },
            ExpectElement(.id(card.part(.locate))),
            ExpectElement(.id(card.part(.cancel))),
            Expect("no chat started") { $0.app.chat == nil },
            Snapshot("install-card"),
            Press(.id(card.part(.install))),
            WaitForElement(.id(card.part(.working))),
            Expect("the download's size in the stage line", found: { _ in CLIInstalls.shared.storyState }) { _ in
                guard let line = CLIInstalls.shared.storyState else { return false }
                return line.hasPrefix("installing: Downloading · ") && line.hasSuffix(" of 29 MB")
            },
            Snapshot("install-progress"),
            WaitForElement(.id(card.part(.done)), timeout: .seconds(20)),
            ExpectElement(.id(StoryID.NewTab.missing(provider)), .absent),
            ExpectElement(.id(card.part(.working)), .absent),
            Snapshot("install-done"),
            ExpectElement(.id(card), .absent, timeout: .seconds(5)),
            Press(.id(StoryID.NewTab.provider(provider))),
            Expect("a \(provider) chat started", found: { $0.app.chat?.providerID }) { $0.app.chat?.providerID == provider },
        ]
    }
}

final class InstallFailsOffline: Storyline {
    override class var tags: Set<Tag> { [.chat] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let provider = variant.provider ?? "claude"
        let other = provider == "claude" ? "codex" : "claude"
        let card = StoryID.NewTab.install
        return [
            FakeMac(provider, installer: FakeMac.offline),
            UseScript(CLIScript(turns: [CLIScript.reply("OK")])),
            OpenFolder(),
            FakeMac.readStatus(provider, other),
            WaitForElement(.id(StoryID.NewTab.missing(provider))),
            Press(.id(StoryID.NewTab.provider(provider))),
            Press(.id(card.part(.install))),
            WaitForElement(.id(card.part(.retry)), timeout: .seconds(15)),
            Expect("one reason: offline", found: { _ in CLIInstalls.shared.storyState }) { _ in CLIInstalls.shared.storyState == "failed: No internet connection." },
            ExpectElement(.id(card.part(.copy))),
            ExpectElement(.id(card.part(.working)), .absent),
            ExpectElement(.id(StoryID.NewTab.missing(provider))),
            Snapshot("install-failed"),
            Do("the network back") { _ in CLIInstaller.standIn.value?.script = try FakeMac.script(FakeMac.succeeds) },
            Press(.id(card.part(.retry))),
            WaitForElement(.id(card.part(.done)), timeout: .seconds(20)),
            ExpectElement(.id(StoryID.NewTab.missing(provider)), .absent),
        ]
    }
}

private struct FakeMac: Step {
    let provider: String
    let installer: String
    var label: String { "A Mac without \(provider), its installer a fake" }
    var timeout: Duration? { nil }

    init(_ provider: String, installer: String) {
        self.provider = provider
        self.installer = installer
    }

    func run(_ story: StoryContext) async throws {
        guard case .scripted = story.flags.cli else { throw StoryFailure.other("the install storylines need --cli scripted") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("kore-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        CLIExecutable.look(in: CLILocator.Places(home: home, path: [], system: [], applications: []))
        CLIInstaller.standIn.value = .init(script: try Self.script(installer), environment: ["HOME": home.path])
        ScriptedAccounts.shared.lookup.insert(provider)
    }

    static func readStatus(_ providers: String...) -> Do {
        Do("Kore reads the CLIs' status, as at launch") { _ in
            for provider in providers { Task { await AccountStore.shared.refresh(provider) } }
        }
    }

    static func script(_ text: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kore-installer-\(abs(text.hashValue)).sh")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    static let succeeds = """
        echo "Setting up $1"
        sleep 0.4
        echo "Downloading $1 · 9 of 29 MB"
        sleep 0.8
        echo "Downloading $1 · 18 of 29 MB"
        sleep 1.2
        echo "Verifying checksum"
        sleep 0.3
        echo "Installing to $HOME/.local/bin"
        mkdir -p "$HOME/.local/bin"
        printf '#!/bin/sh\\necho "1.0.0 (fake)"\\n' > "$HOME/.local/bin/$1"
        chmod +x "$HOME/.local/bin/$1"
        sleep 0.3
        echo "Installed successfully"
        """

    static let offline = """
        echo "Downloading $1"
        sleep 0.4
        echo "curl: (6) Could not resolve host: downloads.example" >&2
        exit 6
        """
}
