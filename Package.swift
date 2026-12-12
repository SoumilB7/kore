// swift-tools-version: 6.2
import PackageDescription

/// Release builds optimise for size: a UI app gains nothing measurable from -O's larger code.
let releaseForSize: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]

let package = Package(
    name: "Kore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "KoreCore", targets: ["KoreCore"]),
        .executable(name: "Kore", targets: ["Kore"]),
        .executable(name: "kore-cli", targets: ["kore-cli"]),
        .executable(name: "kore-host", targets: ["kore-host"]),
        .executable(name: "kore-command", targets: ["kore-command"]),
        .executable(name: "kore-storylines", targets: ["kore-storylines"]),
        .executable(name: "kore-fake-cli", targets: ["kore-fake-cli"]),
        .executable(name: "kore-power-bench", targets: ["kore-power-bench"]),
        .executable(name: "korenet-e2e", targets: ["korenet-e2e"]),
        .executable(name: "korenet-rig", targets: ["korenet-rig"]),
        .executable(name: "korenet-live", targets: ["korenet-live"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", revision: "caa1bdd3f1396c5b0ed66121f299d1c8b42bc94c"),
        // CryptoKit's API off macOS, for kore-host on Linux only.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        // A notebook's LaTeX, typeset natively (CoreText, the Latin Modern math font).
        .package(url: "https://github.com/mgriebling/SwiftMath.git", exact: "1.8.0"),
    ],
    targets: [
        .target(
            name: "KoreCore", dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))],
            swiftSettings: releaseForSize),
        // The chat engine without UI: the CLIs' backends and translators, chat events, account
        // calls and the chat state that has no view code. No SwiftUI, AppKit or Combine, so a
        // headless host can build on it; nothing here imports KoreUI.
        .target(name: "src", dependencies: ["KoreCore", "AgentTools"], swiftSettings: releaseForSize),
        // The window model without UI (`z-docs/kore-host-replica.md` S3): a folder's History and a
        // window's tab groups, as the Mac's `Workspace` holds them, so kore-host can hold the same.
        // No SwiftUI or AppKit; builds wherever kore-host does.
        .target(name: "KoreModel", dependencies: ["src", "KoreCore", "AgentTools", "LinkProtocol"], swiftSettings: releaseForSize),
        // The app's views and the stores they show, over `src`; `Kore` is its launcher. Other
        // targets in this package reach its `package` declarations.
        .target(
            name: "KoreUI", dependencies: ["src", "KoreModel", "AgentTools", "HostClient", "KoreCore", "KoreTrust", .product(name: "SwiftTerm", package: "SwiftTerm"), .product(name: "SwiftMath", package: "SwiftMath")],
            // mermaid.js for the diagram preview: bundled, so it never loads from the network.
            resources: [.copy("Resources/mermaid.min.js")], swiftSettings: releaseForSize),
        // The local link (`z-docs/link-protocol.md`): a companion app on the same Mac, allowed by
        // the user at a ring, follows chats and acts in them under Kore's rules. Asleep (no
        // socket, timer or observer) until then.
        // The link's protocol: wire types, framing, the HMAC handshake, policy and the projector,
        // over `src`. No UI and no Mac-only parts, so a host without the app can serve it.
        // zlib, for the link's frame compression (`LinkZip`): the system's on macOS, the static
        // Linux SDK's `libz.a` for kore-host.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(
            name: "LinkProtocol",
            dependencies: ["src", "KoreCore", "KoreTrust", "AgentTools", "CZlib", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))],
            swiftSettings: releaseForSize),
        // A Mac window's chats on a box (`kore-host` over SSH): the transport, the link client, the
        // local copy per chat, and the chat backend that runs a `Chat` through the link. No UI;
        // KoreUI holds the one seam. Asleep until a window on a box opens.
        .target(name: "HostClient", dependencies: ["src", "LinkProtocol", "KoreCore", "KoreTrust", "Tailnet", "KoreNet"], swiftSettings: releaseForSize),
        // KoreNet (phase 18): one device net for Mac, box and phone over the owner's tailnet. No UI,
        // all three build for static musl. KoreTrust: device records, the device book, the binding,
        // identity proofs, raises and the policy table.
        .target(
            name: "KoreTrust", dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))],
            swiftSettings: releaseForSize),
        // Tailnet: Tailscale's LocalAPI (installed tailscaled) or the `kore-tailnet` sidecar's fds.
        .target(name: "Tailnet", dependencies: ["KoreTrust", "KoreHostSys"], swiftSettings: releaseForSize),
        // KoreNet: link 2.0 framing, the session handshake and scheduler, paths, the listener.
        // Payloads are opaque here: it never imports LinkProtocol.
        .target(name: "KoreNet", dependencies: ["KoreTrust", "Tailnet", "KoreHostSys"], swiftSettings: releaseForSize),
        .target(
            name: "KoreLink", dependencies: ["KoreUI", "KoreModel", "LinkProtocol", "HostClient", "AgentTools", "src", "KoreCore", "KoreTrust", "Tailnet", "KoreNet", "KoreHostSys"], swiftSettings: releaseForSize),
        // kore-host: Kore's chats on a headless machine (phase 17), served over the link. It
        // never links KoreUI or KoreLink, and the Mac app never links it.
        // `VERSION` links to the package's own: the version kore-host says (`--version`, the welcome).
        .target(
            name: "KoreHost", dependencies: ["src", "KoreModel", "LinkProtocol", "KoreCore", "KoreHostSys", "AgentTools", "KoreTrust", "Tailnet", "KoreNet"], resources: [.embedInCode("VERSION")],
            swiftSettings: releaseForSize),
        // kore-host's calls Swift can't make (variadic ones): huge pages off on Linux,
        // and its pseudo-terminals (`forkpty`, `TIOCSWINSZ`, `pidfd_open`).
        .target(name: "KoreHostSys", linkerSettings: [.linkedLibrary("util", .when(platforms: [.linux]))]),
        .executableTarget(name: "kore-host", dependencies: ["KoreHost", "KoreCore", "LinkProtocol", "KoreNet"], swiftSettings: releaseForSize),
        .executableTarget(name: "Kore", dependencies: ["KoreUI", "KoreCore", "KoreLink"], swiftSettings: releaseForSize),
        .executableTarget(name: "kore-cli", dependencies: ["KoreCore"], swiftSettings: releaseForSize),
        // The `kore` command in Kore.app (Contents/Helpers/kore): the reads over Kore's agent
        // channel (`z-docs/agent-protocol.md`) and `kore mcp`; opening and `kore setup` stay the
        // zsh script's. Foundation only, so it stays small and starts fast.
        .executableTarget(name: "kore-command", dependencies: ["AgentTools", "KoreNet"], swiftSettings: releaseForSize),
        // The `kore_app` tools as an MCP server lists them, and the stdio server: one list for
        // `kore mcp` on the Mac and `kore-host mcp` on a box. Foundation only.
        .target(name: "AgentTools", swiftSettings: releaseForSize),
        // User storylines (phase 12): the engine, steps, scripted CLI and catalogue, and the app
        // with them inside. Neither is part of Kore.app.
        .target(name: "KoreStorylines", dependencies: ["KoreUI", "KoreModel", "src", "KoreCore", "KoreLink", "LinkProtocol", "HostClient", "AgentTools"], swiftSettings: releaseForSize),
        .executableTarget(name: "kore-storylines", dependencies: ["KoreStorylines", "KoreUI"], swiftSettings: releaseForSize),
        // Plays recorded CLI sessions as `claude` / `codex` for storylines.
        .executableTarget(name: "kore-fake-cli", dependencies: ["KoreCore"], swiftSettings: releaseForSize),
        // Synthetic held views, without accounts, CLIs, navigation pacing or sampling timers.
        .executableTarget(name: "kore-power-bench", dependencies: ["KoreUI"], swiftSettings: releaseForSize),
        // The Mac end of `scripts/tests/korenet-e2e.sh`: KoreNet's own code against an isolated
        // kore-host over real Tailscale. Not part of Kore.app.
        .executableTarget(name: "korenet-e2e", dependencies: ["KoreNet", "KoreTrust", "Tailnet"]),
        // The Mac end of `scripts/tests/korenet-real`: Kore.app's HostClient without its UI,
        // against Docker boxes on a local Headscale. Not part of Kore.app.
        .executableTarget(name: "korenet-rig", dependencies: ["HostClient", "KoreCore", "KoreNet", "KoreTrust", "Tailnet", "LinkProtocol"]),
        // scripts/tests/korenet-live: the same, against a real box over KoreNet only (SSHGuard on).
        .executableTarget(name: "korenet-live", dependencies: ["HostClient", "KoreCore", "KoreNet", "KoreTrust", "Tailnet", "LinkProtocol", "src"]),
        // `swift test`: Swift Testing, in the Command Line Tools (phase 12's core layer).
        // Each test process's own `UserDefaults.standard` (never the test runner's shared domain).
        .target(name: "KoreTestDefaults", path: "Tests/Support/KoreTestDefaults"),
        .testTarget(name: "KoreCoreTests", dependencies: ["KoreCore", "AgentTools", "kore-fake-cli", "KoreTestDefaults"]),
        .testTarget(name: "KoreUITests", dependencies: ["KoreUI", "KoreModel", "src", "KoreCore", "kore-fake-cli", "KoreTestDefaults"]),
        .testTarget(
            name: "KoreLinkTests",
            dependencies: [
                "KoreLink", "LinkProtocol", "HostClient", "KoreHost", "AgentTools", "KoreUI", "KoreModel", "src", "KoreCore", "kore-host", "KoreTrust", "Tailnet",
                "KoreNet", "KoreHostSys", "KoreTestDefaults",
            ]),
        .testTarget(name: "KoreHostTests", dependencies: ["KoreHost", "AgentTools", "HostClient", "LinkProtocol", "src", "KoreCore", "kore-host", "KoreTrust", "Tailnet", "KoreNet", "KoreTestDefaults"]),
        .testTarget(name: "HostClientTests", dependencies: ["HostClient", "KoreHost", "LinkProtocol", "src", "KoreCore", "KoreTrust", "Tailnet", "KoreNet", "AgentTools", "kore-command", "KoreTestDefaults"]),
        // KoreNet end to end in one process: the real Mac stack, real kore-host daemons and an
        // emulated phone over a shared in-memory tailnet, played through many event orders.
        .testTarget(
            name: "KoreNetSystemTests",
            dependencies: [
                "KoreLink", "KoreUI", "HostClient", "KoreHost", "LinkProtocol", "src", "KoreCore", "KoreTrust", "Tailnet", "KoreNet", "KoreHostSys", "KoreTestDefaults",
            ]),
        .testTarget(name: "NetTrustTests", dependencies: ["KoreNet", "Tailnet", "KoreTrust", "KoreHostSys"]),
        .testTarget(name: "StorylineTests", dependencies: ["KoreStorylines", "KoreUI", "src", "KoreCore", "KoreTestDefaults"]),
    ]
)
