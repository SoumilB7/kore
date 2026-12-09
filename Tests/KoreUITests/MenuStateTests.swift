import Foundation
import Observation
@testable import src
import Testing

@testable import KoreUI

/// The menu bar reads a window's `menu`, written only when an item it shows changes.
@MainActor
struct MenuStateTests {
    private final class Count: @unchecked Sendable { var value = 0 }

    private func settled(_ done: () -> Bool) async {
        for _ in 0..<100 where !done() { await Task.yield() }
    }

    @Test func aTabSwitchThatChangesNoItemWritesNoMenu() async {
        let workspace = Workspace(folder: FileManager.default.temporaryDirectory, restore: false)
        for _ in 0..<2 { _ = workspace.start(provider: "claude") }
        #expect(workspace.tabs.compactMap(\.chat).count == 2)
        await settled { false }
        let writes = Count()
        func watch() { withObservationTracking { _ = workspace.menu } onChange: { writes.value += 1 } }
        watch()
        workspace.select(workspace.tabs[0])
        await settled { false }
        workspace.select(workspace.tabs[1])
        await settled { false }
        #expect(writes.value == 0)
        // Stop turns on with the shown chat's turn.
        workspace.activeTab.chat?.status.setRunning(true)
        await settled { workspace.menu.stop }
        #expect(workspace.menu.stop && writes.value == 1)
    }
}
