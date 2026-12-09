import AppKit
import Foundation
import KoreCore
import Testing
@testable import HostClient
@testable import src

@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests {
    @MainActor
    @Suite("arsenal across a relaunch", .serialized)
    struct ArsenalRelaunchTests {
        static let domain = "kore-arsenal-relaunch-tests"
        static let session = SessionSummary(id: "s-relaunch", agent: .claude, title: "Kept", updated: .now)

        static func chat() throws -> Chat {
            Chat(provider: try #require(Registry.provider("claude")), folder: URL(fileURLWithPath: "/tmp/kore-arsenal-relaunch-tests"), resume: session)
        }

        static func quit() {
            AgentGrants.stopAll()
            Arsenal.shared.adopt(allowed: false)
        }

        static func rig(_ body: (UserDefaults) throws -> Void) throws {
            let before = (AgentGrants.defaults, ArsenalMemory.defaults, AgentChannel.directory, HostConnection.toolCalls)
            UserDefaults.standard.removePersistentDomain(forName: domain)
            let defaults = try #require(UserDefaults(suiteName: domain))
            AgentGrants.defaults = defaults
            ArsenalMemory.defaults = defaults
            AgentChannel.directory = URL(fileURLWithPath: "/tmp/kar-\(UUID().uuidString.prefix(8))", isDirectory: true)
            defer {
                quit()
                AgentTaps.setAllowed = nil
                AgentTaps.setTier = nil
                AgentTaps.stopAll = nil
                (AgentGrants.defaults, ArsenalMemory.defaults, AgentChannel.directory, HostConnection.toolCalls) = before
                UserDefaults.standard.removePersistentDomain(forName: domain)
            }
            quit()
            try body(defaults)
        }

        @Test func theSwitchAndAChatsTierComeBackInANewProcess() throws {
            try Self.rig { _ in
                AgentGrants.install()
                #expect(!Arsenal.shared.allowed)

                let chat = try Self.chat()
                Arsenal.shared.flip(chat)
                Arsenal.shared.choose(.drive, chat)
                #expect(Arsenal.shared.allowed && chat.arsenal == .drive && AgentChannel.current != nil)
                Arsenal.shared.closed(chat)
                Self.quit()
                #expect(AgentChannel.current == nil && !Arsenal.shared.allowed)

                let second = try #require(UserDefaults(suiteName: Self.domain))
                #expect(second.bool(forKey: AgentGrants.switchKey))
                AgentGrants.defaults = second
                ArsenalMemory.defaults = second
                AgentGrants.install()
                #expect(Arsenal.shared.allowed)
                let back = try Self.chat()
                Arsenal.shared.restore(back)
                #expect(back.arsenal == .drive && AgentGrants.tier(chat: back.id.uuidString) == .drive && AgentChannel.current != nil)

                Arsenal.shared.setAllowed(false)
                let third = try #require(UserDefaults(suiteName: Self.domain))
                #expect(!third.bool(forKey: AgentGrants.switchKey) && third.array(forKey: ArsenalMemory.defaultsKey) == nil)
                #expect(back.arsenal == nil && AgentChannel.current == nil)
            }
        }

        @Test func aChatOpenBeforeTheSwitchIsReadComesBackToo() throws {
            try Self.rig { defaults in
                defaults.set(true, forKey: AgentGrants.switchKey)
                ArsenalMemory.keep(.own, under: "claude:" + Self.session.id)
                let chat = try Self.chat()
                Arsenal.shared.restore(chat)
                #expect(chat.arsenal == nil)
                let workspace = Workspace(folder: chat.folder, restore: false)
                workspace.tabs[0].chat = chat
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                workspace.window = window
                defer { workspace.window = nil }
                AgentGrants.install()
                #expect(chat.arsenal == .own && AgentGrants.tier(chat: chat.id.uuidString) == .own && AgentChannel.current != nil)
            }
        }
    }
}
