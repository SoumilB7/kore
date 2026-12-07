import Foundation
import KoreCore
import KoreLink
import KoreUI

// Started as a CLI's or a shell's trampoline, this becomes that program and goes no further.
Disclaim.execIfAsked()
// `--locate-cli claude|codex` (`kore setup`): the binary Kore would run, printed, with no window.
if let status = CLIExecutable.headless(CommandLine.arguments) { exit(status) }
// Opened from a chat's shell, Kore inherits that chat's agent pass: dropped, so no terminal,
// kernel, helper or `open` Kore starts can pass as that chat (each chat's CLI gets its own).
KoreReach.dropInheritedAgentCredentials()
// A write to a closed socket or pipe fails with EPIPE, never SIGPIPE ending Kore outright (each
// socket and pipe Kore writes to says so too). Children don't inherit it: Process, Disclaim's
// spawn and the terminal's reset every signal to its default.
signal(SIGPIPE, SIG_IGN)
Disclaim.trampoline = Bundle.main.executablePath
// Kore's own NSApp, before anything makes AppKit's: an exception out of a Swift job ends Kore there.
KoreApplication.install()
// Tooltips (a tab's full name) at 90% of the system's usual second.
UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 900])
// The local link's doorbell: a ring wakes it; nothing of it runs before.
LinkTaps.doorbell = { LinkDoorbell.ring($0, $1) }
// Phones over KoreNet: the listener follows KoreNet's switch once it's made (nothing while off).
MacNetSwitch.install()
// Devices (the network icon's popup) reads the phones through it.
MacNetDevices.install()
// Arsenal's way to the agent channel; no chat has it at launch, so nothing opens.
AgentGrants.install()
// Stop all and the switch turned off reach every box, a box away owed it till it links (not a dev run's).
if !KoreReach.isDevRun(ProcessInfo.processInfo.environment) { Arsenal.shared.reachBoxes() }
// A chat's own reminder reaches Kore with its Arsenal off: the socket stays while the switch is on.
AgentGrants.ownReminders = true
AgentChannel.sync()
KoreApp.main()
