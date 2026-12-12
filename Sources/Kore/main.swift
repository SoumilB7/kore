import Foundation
import KoreCore
import KoreLink
import KoreUI

Disclaim.execIfAsked()
if let status = CLIExecutable.headless(CommandLine.arguments) { exit(status) }
// Drop the agent pass inherited from a chat's shell, or anything Kore spawns could act as that chat.
KoreReach.dropInheritedAgentCredentials()
// Ignore SIGPIPE so dead peers give EPIPE; every child spawn must reset signals to default (SIG_IGN inherits).
signal(SIGPIPE, SIG_IGN)
Disclaim.trampoline = Bundle.main.executablePath
// Must run before anything touches NSApp, or AppKit creates a plain NSApplication instead.
KoreApplication.install()
UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 900])
LinkTaps.doorbell = { LinkDoorbell.ring($0, $1) }
MacNetSwitch.install()
MacNetDevices.install()
AgentGrants.install()
if !KoreReach.isDevRun(ProcessInfo.processInfo.environment) { Arsenal.shared.reachBoxes() }
AgentGrants.ownReminders = true
AgentChannel.sync()
KoreApp.main()
