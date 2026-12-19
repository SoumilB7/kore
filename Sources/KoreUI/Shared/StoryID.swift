import Foundation
import src
import SwiftUI

package struct StoryID: Hashable, Sendable, CustomStringConvertible {
    package let raw: String
    package var description: String { raw }

    package init(_ area: Area, _ element: String? = nil, key: String? = nil) {
        var raw = area.rawValue
        if let element { raw += "." + element }
        if let key { raw += "[" + key.replacingOccurrences(of: "]", with: "%5D") + "]" }
        self.raw = raw
    }

    private init(raw: String) { self.raw = raw }

    package func part(_ part: Part) -> StoryID { StoryID(raw: raw + "." + part.rawValue) }

    package enum Area: String, Sendable, CaseIterable {
        case titlebar, tabs, newtab, composer, transcript, approval, agentmap, history, explorer, editor, quickopen,
            search, changes, viewer, usage, welcome, terminal, board, ask, notebook
    }

    package enum Part: String, Sendable, CaseIterable {
        case fork, rollback, copy, stop, close, chevron, open, cancel, allow, always, deny, approveplan, keepplanning, archive
        case next, previous, reload, keep, compare, field, toggle, replace, indent, lineendings, language, add, done
        case autoaccept, replaceall, ticks, reset, use, method, `switch`, credentials, choose, save, share, track, outside, extended
        case signIn = "signin", signOut = "signout"
        case settings
        case limitReset = "limitreset"
        case install, retry, locate
        case `continue`, background, submit, other
        case working
        case stuck
        case needsYou = "needsyou"
        case stoppedForAccount
        case stoppedForResources
        case reportsHeld
        case hover, lit, focus
        case sideways
        case input
        case name
        case card
        case title
        case selected
        case arsenal
        case reminder
        case remindsIn = "remindsin"
        case sendNow = "sendnow", edit, delete
    }
}

extension StoryID {
    package enum Tip {
        package static let shown = StoryID(.ask, "tip")
    }

    package enum Ask {
        package static let card = StoryID(.ask, "card")
        package static func choice(_ title: String) -> StoryID { StoryID(.ask, "choice", key: title) }
        package static let field = StoryID(.ask, "card").part(.field)
        package static let tick = StoryID(.ask, "card").part(.toggle)
    }

    package enum Titlebar {
        package static let explorer = StoryID(.titlebar, "explorer")
        package static let history = StoryID(.titlebar, "history")
        package static let quitNotice = StoryID(.titlebar, "quitnotice")
        package static let agents = StoryID(.titlebar, "agents")
        package static let commands = StoryID(.titlebar, "commands")
        package static let newtab = StoryID(.titlebar, "newtab")
        package static let arsenal = StoryID(.titlebar, "arsenal")
        package static let awake = StoryID(.titlebar, "awake")
        package static func awakeMode(_ id: String) -> StoryID { StoryID(.titlebar, "awake.mode", key: id) }
        package static let overflow = StoryID(.titlebar, "overflow")
        package static let hiddenTabs = StoryID(.titlebar, "overflow.list")
        package static func hiddenTab(_ id: UUID) -> StoryID { StoryID(.titlebar, "overflow.tab", key: id.uuidString) }
        static func hiddenCount(_ n: Int) -> StoryID { StoryID(.titlebar, "overflow.count", key: String(n)) }
        package static let tabName = StoryID(.titlebar, "tabname")
        package static let boxSync = StoryID(.titlebar, "boxsync")
    }

    package enum Boxes {
        package static func place(_ key: String) -> StoryID { StoryID(.titlebar, "boxes.place", key: key) }
        package static let add = StoryID(.titlebar, "boxes.add")
        package static let field = StoryID(.titlebar, "boxes.field")
        package static let line = StoryID(.welcome, "boxes.line")
        package static let route = StoryID(.welcome, "boxes.route")
        package static let cardRoute = StoryID(.titlebar, "boxes.cardRoute")
        package static func folder(_ path: String) -> StoryID { StoryID(.titlebar, "boxes.folder", key: path) }
        package static func chat(_ id: String) -> StoryID { StoryID(.titlebar, "boxes.chat", key: id) }
        package static let browser = StoryID(.titlebar, "boxes.browser")
        package static func entry(_ name: String) -> StoryID { StoryID(.titlebar, "boxes.entry", key: name) }
        package static let offline = StoryID(.titlebar, "boxes.offline")
    }

    package enum Tabs {
        package static func tab(_ id: UUID) -> StoryID { StoryID(.tabs, "tab", key: id.uuidString) }
        package static func file(_ relativePath: String) -> StoryID { StoryID(.tabs, "file", key: relativePath) }
        package static let strip = StoryID(.tabs, "strip")
    }

    package enum NewTab {
        package static func provider(_ id: String) -> StoryID { StoryID(.newtab, "provider", key: id) }
        package static func missing(_ id: String) -> StoryID { StoryID(.newtab, "missing", key: id) }
        package static let install = StoryID(.newtab, "install")
        package static let update = StoryID(.newtab, "update")
    }

    package enum Composer {
        package static let refusalSwitch = StoryID(.composer, "refusal.switch")
        package static let field = StoryID(.composer, "field")
        package static let send = StoryID(.composer, "send")
        package static let sendAtReset = StoryID(.composer, "sendatreset")
        package static let stop = StoryID(.composer, "stop")
        package static let attach = StoryID(.composer, "attach")
        package static let slash = StoryID(.composer, "slash")
        package static let mode = StoryID(.composer, "mode")
        package static let model = StoryID(.composer, "model")
        package static let models = StoryID(.composer, "models")
        package static func modelChip(_ id: String) -> StoryID { StoryID(.composer, "models.chip", key: id) }
        package static func modelFamily(_ name: String) -> StoryID { StoryID(.composer, "models.family", key: name) }
        package static func modelFold(_ name: String) -> StoryID { StoryID(.composer, "models.more", key: name) }
        package static let effort = StoryID(.composer, "effort")
        package static func effortLevel(_ level: String) -> StoryID { StoryID(.composer, "effort.level", key: level) }
        package static let fastMode = StoryID(.composer, "fastmode")
        package static let remote = StoryID(.composer, "remote")
        package static let modes = StoryID(.composer, "modes")
        package static func modeRow(_ id: String) -> StoryID { StoryID(.composer, "modes.row", key: id) }
        package static let planAllow = StoryID(.composer, "modes.planallow")
        package static let context = StoryID(.composer, "context")
        package static let chip = StoryID(.composer, "chip")
        package static func attachment(_ name: String) -> StoryID { StoryID(.composer, "attachment", key: name) }
        package static func command(_ name: String) -> StoryID { StoryID(.composer, "command", key: name) }
        package static func mention(_ id: String) -> StoryID { StoryID(.composer, "mention", key: id) }
        package static let usageCue = StoryID(.composer, "usagecue")
        package static let usage = StoryID(.composer, "usage")
        package static let account = StoryID(.composer, "account")
        package static func accountField(_ name: String) -> StoryID { StoryID(.composer, "account.field", key: name) }
        package static func accountMethod(_ path: String) -> StoryID { StoryID(.composer, "account.method", key: path) }
        package static func accountLogin(_ id: String) -> StoryID { StoryID(.composer, "account.login", key: id) }
        package static let accountPrivacy = StoryID(.composer, "account.privacy")
        package static func accountChoice(_ picker: String, _ value: String) -> StoryID {
            StoryID(.composer, "account.choice", key: picker + "/" + value)
        }
        package static func usageLimit(_ title: String) -> StoryID { StoryID(.composer, "usage.limit", key: title) }
        package static func usageReset(_ id: String?) -> StoryID { StoryID(.composer, "usage.reset", key: id ?? "") }
        package static let importLine = StoryID(.composer, "import")
        package static let importer = StoryID(.composer, "importer")
        package static func importRow(_ id: String) -> StoryID { StoryID(.composer, "importer.row", key: id) }
        package static func queued(_ id: UUID) -> StoryID { StoryID(.composer, "queued", key: id.uuidString) }
    }

    package enum UsageModal {
        package static let card = StoryID(.usage, "modal")
        package static func limit(_ title: String) -> StoryID { StoryID(.usage, "limit", key: title) }
        package static func chat(_ id: String) -> StoryID { StoryID(.usage, "chat", key: id) }
    }

    package enum Transcript {
        package static func user(_ entry: UUID) -> StoryID { StoryID(.transcript, "user", key: entry.uuidString) }
        package static func sender(_ entry: UUID) -> StoryID { StoryID(.transcript, "sender", key: entry.uuidString) }
        package static func report(_ entry: UUID, _ index: Int) -> StoryID { StoryID(.transcript, "report", key: "\(entry.uuidString)/\(index)") }
        static let railTag = StoryID(.transcript, "railTag")
        package static func reports(_ entry: UUID) -> StoryID { StoryID(.transcript, "reports", key: entry.uuidString) }
        package static func attachment(_ name: String) -> StoryID { StoryID(.transcript, "attachment", key: name) }
        package static func answer(_ entry: UUID) -> StoryID { StoryID(.transcript, "answer", key: entry.uuidString) }
        package static func summary(_ entry: UUID) -> StoryID { StoryID(.transcript, "summary", key: entry.uuidString) }
        package static func fold(_ turn: String) -> StoryID { StoryID(.transcript, "fold", key: turn) }
        package static func tool(_ id: String) -> StoryID { StoryID(.transcript, "tool", key: id) }
        package static func fileName(_ name: String) -> StoryID { StoryID(.transcript, "file-name", key: name) }
        package static func explored(_ id: String) -> StoryID { StoryID(.transcript, "explored", key: id) }
        package static func agent(_ id: String) -> StoryID { StoryID(.transcript, "agent", key: id) }
        package static func changes(_ turn: String) -> StoryID { StoryID(.transcript, "changes", key: turn) }
        package static func code(_ path: [Int]) -> StoryID { StoryID(.transcript, "code", key: path.map(String.init).joined(separator: ".")) }
        package static func table(_ path: [Int]) -> StoryID { StoryID(.transcript, "table", key: path.map(String.init).joined(separator: ".")) }
        package static let earlier = StoryID(.transcript, "earlier")
        package static let gap = StoryID(.transcript, "gap")
        package static let rail = StoryID(.transcript, "rail")
        package static func railCount(_ back: Int) -> StoryID { StoryID(.transcript, "rail-count", key: "\(back)") }
        package static let spinner = StoryID(.transcript, "spinner")
        package static func retry(_ turn: String) -> StoryID { StoryID(.transcript, "retry", key: turn) }
        package static func retryOn(_ turn: String) -> StoryID { StoryID(.transcript, "retry.on", key: turn) }
        package static func addContext(_ turn: String) -> StoryID { StoryID(.transcript, "retry.context", key: turn) }
        package static let stalledRetry = StoryID(.transcript, "stalled-retry")
        package static let stalledStop = StoryID(.transcript, "stalled-stop")
        package static func signIn(_ turn: String) -> StoryID { StoryID(.transcript, "signin", key: turn) }
        package static func continues(_ turn: String) -> StoryID { StoryID(.transcript, "continues", key: turn) }
        package static func outcome(_ turn: String) -> StoryID { StoryID(.transcript, "outcome", key: turn) }
        package static func slept(_ turn: String) -> StoryID { StoryID(.transcript, "slept", key: turn) }
        package static func compacted(_ entry: UUID) -> StoryID { StoryID(.transcript, "compacted", key: entry.uuidString) }
        package static func peer(_ entry: UUID) -> StoryID { StoryID(.transcript, "peer", key: entry.uuidString) }
        package static func pinned(_ entry: UUID) -> StoryID { StoryID(.transcript, "pinned", key: entry.uuidString) }
    }

    package enum Approval {
        package static func card(_ id: String) -> StoryID { StoryID(.approval, key: id) }
        package static func other(_ question: String) -> StoryID { StoryID(.approval, "other", key: question) }
        package static func option(_ question: String, _ label: String) -> StoryID { StoryID(.approval, "option", key: question + "/" + label) }
        package static func tab(_ card: String, _ index: Int) -> StoryID { StoryID(.approval, "tab", key: "\(card)/\(index)") }
        package static func preview(_ question: String, _ label: String) -> StoryID { StoryID(.approval, "preview", key: question + "/" + label) }
    }

    package enum AgentMap {
        package static func row(_ agent: String) -> StoryID { StoryID(.agentmap, "row", key: agent) }
        package static let sash = StoryID(.agentmap, "sash")
        package static let pane = StoryID(.agentmap, "pane")
        package static func wires(_ agent: String) -> StoryID { StoryID(.agentmap, "wires", key: agent) }
        package static func ended(_ group: String) -> StoryID { StoryID(.agentmap, "ended", key: group) }
        package static let chat = StoryID(.agentmap, "chat")
        package static let menu = StoryID(.agentmap, "menu")
        package static func command(_ id: String) -> StoryID { StoryID(.agentmap, "command", key: id) }
        package static let stopAll = StoryID(.agentmap, "stopall")
        package static let outlived = StoryID(.agentmap, "outlived")
        package static let moreCommands = StoryID(.agentmap, "morecommands")
        package static let doneCommands = StoryID(.agentmap, "donecommands")
        package static let open = StoryID(.agentmap, "open")
        package static let stop = StoryID(.agentmap, "stop")
        package static let close = StoryID(.agentmap, "close")
        package static let failure = StoryID(.agentmap, "failure")
    }

    package enum AgentTab {
        package static let prompt = StoryID(.agentmap, "tabprompt")
        package static let promptToggle = StoryID(.agentmap, "tabprompttoggle")
        package static let crumb = StoryID(.agentmap, "tabcrumb")
        package static let end = StoryID(.agentmap, "tabend")
    }

    package enum Welcome {
        package static func recent(_ path: String) -> StoryID { StoryID(.welcome, "recent", key: path) }
    }

    package enum History {
        package static let search = StoryID(.history, "search")
        package static func row(_ session: String) -> StoryID { StoryID(.history, "row", key: session) }
        package static let pasteLine = StoryID(.history, "paste")
    }

    package enum Explorer {
        package static func row(_ relativePath: String) -> StoryID { StoryID(.explorer, "row", key: relativePath) }
        package static func segment(_ relativePath: String) -> StoryID { StoryID(.explorer, "segment", key: relativePath) }
        package static let newfile = StoryID(.explorer, "newfile")
        package static let newfolder = StoryID(.explorer, "newfolder")
        package static let refresh = StoryID(.explorer, "refresh")
        static let collapse = StoryID(.explorer, "collapse")
        package static let namefield = StoryID(.explorer, "namefield")
        package static let title = StoryID(.explorer, "title")
        package static func sticky(_ relativePath: String) -> StoryID { StoryID(.explorer, "sticky", key: relativePath) }
        static let filesTab = StoryID(.explorer, "tab.files")
        package static let searchTab = StoryID(.explorer, "tab.search")
        package static let sash = StoryID(.explorer, "sash")
    }

    package enum Editor {
        package static func text(_ relativePath: String) -> StoryID { StoryID(.editor, key: relativePath) }
        package static func gutterFold(_ line: Int) -> StoryID { StoryID(.editor, "gutter.fold", key: String(line)) }
        package static func foldChip(_ line: Int) -> StoryID { StoryID(.editor, "foldchip", key: String(line)) }

        package enum Find {
            package static let field = StoryID(.editor, "find").part(.field)
            package static let replaceField = StoryID(.editor, "find").part(.replace).part(.field)
            package static let next = StoryID(.editor, "find").part(.next)
            package static let previous = StoryID(.editor, "find").part(.previous)
            package static let close = StoryID(.editor, "find").part(.close)
            package static let toggleReplace = StoryID(.editor, "find").part(.toggle)
            package static let replace = StoryID(.editor, "find").part(.replace)
            static let replaceAll = StoryID(.editor, "find").part(.replaceall)
            package static let ticks = StoryID(.editor, "find").part(.ticks)
        }

        package enum Status {
            package static let indent = StoryID(.editor, "status").part(.indent)
            package static let lineEndings = StoryID(.editor, "status").part(.lineendings)
            package static let language = StoryID(.editor, "status").part(.language)
        }

        package enum Notice {
            package static let reload = StoryID(.editor, "notice").part(.reload)
            package static let keep = StoryID(.editor, "notice").part(.keep)
            package static let compare = StoryID(.editor, "notice").part(.compare)
            package static let retry = StoryID(.editor, "notice.retry")
        }

        package static let rendererToggle = StoryID(.editor, "renderer").part(.toggle)
        package static let rows = StoryID(.editor, "rows")
    }

    package enum QuickOpen {
        package static let field = StoryID(.quickopen, "field")
        package static func row(_ relativePath: String) -> StoryID { StoryID(.quickopen, "row", key: relativePath) }
    }

    package enum Search {
        package static let field = StoryID(.search, "field")
        package static let include = StoryID(.search, "include")
        package static let exclude = StoryID(.search, "exclude")
        package static func result(_ relativePath: String, line: Int) -> StoryID {
            StoryID(.search, "result", key: "\(relativePath):\(line)")
        }
        package static func file(_ relativePath: String) -> StoryID { StoryID(.search, "file", key: relativePath) }
        package static func chevron(_ relativePath: String) -> StoryID { StoryID(.search, "chevron", key: relativePath) }
    }

    package enum Changes {
        package static func file(_ relativePath: String) -> StoryID { StoryID(.changes, "file", key: relativePath) }
        package static let done = StoryID(.changes, "done")
        package static let menu = StoryID(.changes, "menu")
    }

    package enum Viewer {
        package static let close = StoryID(.viewer, "close")
        package static let add = StoryID(.viewer, "add")
        package static let svg = StoryID(.viewer, "svg")
        package static let player = StoryID(.viewer, "player")
    }

    package static let all: [String] = {
        let k = "<key>"
        let fixed: [StoryID] = [
            Terminal.panel, Terminal.newShell, Terminal.close, Terminal.hide, Terminal.maximize, Terminal.sash, Terminal.output, Terminal.stop,
            Titlebar.explorer, Titlebar.history, Titlebar.agents, Titlebar.newtab, Titlebar.awake, Titlebar.overflow,
            Titlebar.hiddenTabs, Titlebar.tabName, Tabs.strip,
            Composer.field, Composer.send, Composer.stop, Composer.attach, Composer.slash, Composer.mode,
            Composer.model, Composer.models, Composer.effort, Composer.modes, Composer.planAllow, Composer.context, Composer.chip, Composer.usageCue, Composer.usageCue.part(.hover),
            Composer.usageCue.part(.close), Composer.usageCue.part(.card), Composer.usage, Composer.usage.part(.open),
            Composer.usage.part(.reset), Composer.account, Composer.account.part(.signIn), Composer.account.part(.method),
            Composer.account.part(.switch), Composer.account.part(.signOut), Composer.account.part(.allow),
            Composer.account.part(.cancel), Composer.account.part(.copy), Composer.account.part(.credentials),
            Composer.account.part(.choose), Composer.account.part(.save),
            Transcript.earlier, Transcript.spinner,
            AgentMap.open, AgentMap.stop, AgentMap.close, AgentMap.chat, AgentMap.pane, History.search,
            Explorer.newfile, Explorer.newfolder, Explorer.refresh, Explorer.collapse, Explorer.namefield,
            Explorer.filesTab, Explorer.searchTab, Explorer.sash,
            Editor.Find.field, Editor.Find.replaceField, Editor.Find.next, Editor.Find.previous, Editor.Find.close,
            Editor.Find.toggleReplace, Editor.Find.replace, Editor.Find.replaceAll, Editor.Find.ticks,
            Editor.Status.indent, Editor.Status.lineEndings, Editor.Status.language,
            Editor.Notice.reload, Editor.Notice.keep, Editor.Notice.compare, Editor.Notice.retry, Editor.rendererToggle, Editor.rows,
            NewTab.install, NewTab.install.part(.install), NewTab.install.part(.method), NewTab.install.part(.locate),
            NewTab.install.part(.cancel), NewTab.install.part(.retry), NewTab.install.part(.copy), NewTab.install.part(.working),
            NewTab.install.part(.done),
            QuickOpen.field, Search.field, Search.include, Search.exclude, Changes.done, Viewer.close, Viewer.add,
            Viewer.svg, Viewer.player,
        ]
        let keyed: [StoryID] = [
            StoryID(.tabs, "tab", key: k), StoryID(.tabs, "tab", key: k).part(.close), StoryID(.tabs, "file", key: k),
            StoryID(.newtab, "provider", key: k), StoryID(.newtab, "missing", key: k), StoryID(.composer, "queued", key: k),
            StoryID(.composer, "attachment", key: k),
            StoryID(.composer, "queued", key: k).part(.cancel),
            StoryID(.composer, "command", key: k), StoryID(.composer, "usage.limit", key: k), StoryID(.composer, "account.field", key: k),
            StoryID(.composer, "account.method", key: k), StoryID(.composer, "account.choice", key: k),
            StoryID(.composer, "models.chip", key: k), StoryID(.composer, "models.family", key: k),
            StoryID(.composer, "models.more", key: k), StoryID(.composer, "effort.level", key: k),
            StoryID(.composer, "modes.row", key: k),
            StoryID(.composer, "usage.reset", key: k), StoryID(.composer, "usage.reset", key: k).part(.use),
            StoryID(.composer, "usage.reset", key: k).part(.allow), StoryID(.composer, "usage.reset", key: k).part(.cancel),
            StoryID(.transcript, "user", key: k), StoryID(.transcript, "attachment", key: k), StoryID(.transcript, "user", key: k).part(.copy),
            StoryID(.transcript, "user", key: k).part(.fork), StoryID(.transcript, "answer", key: k),
            StoryID(.transcript, "answer", key: k).part(.copy), StoryID(.transcript, "answer", key: k).part(.fork),
            StoryID(.transcript, "user", key: k).part(.rollback), StoryID(.transcript, "user", key: k).part(.rollback).part(.done),
            StoryID(.transcript, "user", key: k).part(.hover), StoryID(.transcript, "answer", key: k).part(.rollback),
            StoryID(.transcript, "answer", key: k).part(.rollback).part(.done), StoryID(.transcript, "answer", key: k).part(.hover),
            StoryID(.transcript, "fold", key: k), StoryID(.transcript, "tool", key: k),
            StoryID(.transcript, "explored", key: k), StoryID(.transcript, "agent", key: k),
            StoryID(.transcript, "agent", key: k).part(.stop), StoryID(.transcript, "agent", key: k).part(.open),
            StoryID(.transcript, "changes", key: k), StoryID(.transcript, "compacted", key: k),
            StoryID(.transcript, "peer", key: k), StoryID(.transcript, "signin", key: k),
            StoryID(.transcript, "signin", key: k).part(.signIn),
            StoryID(.titlebar, "awake.mode", key: k), StoryID(.titlebar, "overflow.tab", key: k),
            StoryID(.titlebar, "overflow.count", key: k), StoryID(.transcript, "continues", key: k),
            StoryID(.transcript, "continues", key: k).part(.cancel), StoryID(.transcript, "slept", key: k),
            StoryID(.transcript, "slept", key: k).part(.continue),
            StoryID(.approval, key: k).part(.allow), StoryID(.approval, key: k).part(.always),
            StoryID(.approval, key: k).part(.deny), StoryID(.approval, key: k).part(.approveplan),
            StoryID(.approval, key: k).part(.keepplanning), StoryID(.approval, key: k).part(.autoaccept),
            StoryID(.approval, key: k).part(.submit), StoryID(.approval, "other", key: k),
            StoryID(.approval, "other", key: k).part(.field), StoryID(.approval, "option", key: k),
            StoryID(.approval, "option", key: k).part(.ticks), StoryID(.approval, "option", key: k).part(.lit),
            StoryID(.approval, "option", key: k).part(.hover), StoryID(.approval, "other", key: k).part(.ticks),
            StoryID(.approval, "other", key: k).part(.lit), StoryID(.approval, "other", key: k).part(.hover),
            StoryID(.approval, "tab", key: k), StoryID(.approval, "tab", key: k).part(.done),
            StoryID(.approval, "tab", key: k).part(.lit), StoryID(.approval, "preview", key: k),
            StoryID(.approval, key: k).part(.previous), StoryID(.approval, key: k).part(.next),
            StoryID(.approval, key: k).part(.focus), StoryID(.approval, key: k).part(.done),
            StoryID(.agentmap, "row", key: k), StoryID(.agentmap, "wires", key: k), StoryID(.agentmap, "ended", key: k),
            StoryID(.terminal, "entry", key: k), StoryID(.terminal, "entry", key: k).part(.close),
            StoryID(.history, "row", key: k),
            StoryID(.history, "row", key: k).part(.archive), StoryID(.explorer, "row", key: k),
            StoryID(.explorer, "segment", key: k),
            StoryID(.editor, key: k), StoryID(.editor, "gutter.fold", key: k), StoryID(.editor, "foldchip", key: k),
            StoryID(.quickopen, "row", key: k), StoryID(.search, "result", key: k), StoryID(.changes, "file", key: k),
        ]
        return (fixed + keyed).map(\.raw)
    }()
}

extension View {
    func storyID(_ id: StoryID, press: (@MainActor () -> Void)? = nil) -> some View {
        modifier(StoryTag(id: id.raw, press: press))
    }

    func storyID(_ id: StoryID?, press: (@MainActor () -> Void)? = nil) -> some View {
        modifier(StoryTag(id: id?.raw, press: press))
    }

    func storyAction(_ id: StoryID, press: @escaping @MainActor () -> Void) -> some View {
        modifier(StoryPart(id: id.raw, press: press))
    }

    func storyMark(_ id: StoryID) -> some View {
        modifier(StoryPart(id: id.raw, press: nil))
    }
}

private struct StoryTag: ViewModifier {
    let id: String?
    let press: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content.accessibilityIdentifier(id ?? "").background(StoryAnchor(id: id, press: press))
    }
}

private struct StoryPart: ViewModifier {
    let id: String
    let press: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content.background(StoryAnchor(id: id, press: press))
    }
}

struct StoryAnchor: View {
    let id: String?
    let press: (@MainActor () -> Void)?

    package var body: some View {
        if StoryHost.installed, let id { StoryRegistrar(id: id, press: press) }
    }
}

extension NSView {
    func setStoryID(_ id: StoryID) {
        setAccessibilityIdentifier(id.raw)
        if StoryHost.installed { registerStory(id.raw) }
    }
}

extension StoryID {
    package enum Notebook {
        package static let column = StoryID(.notebook, "column")
        package static func bar(_ action: String) -> StoryID { StoryID(.notebook, "bar", key: action) }
        package static let kernel = StoryID(.notebook, "kernel")
        package static let picker = StoryID(.notebook, "picker")
        package static func pickerSpec(_ name: String) -> StoryID { StoryID(.notebook, "picker.spec", key: name) }
        static func pickerRunning(_ id: String) -> StoryID { StoryID(.notebook, "picker.running", key: id) }
        package static let pickerOther = StoryID(.notebook, "picker.other")
        static let pickerKore = StoryID(.notebook, "picker.kore")
        package static let pickerExisting = StoryID(.notebook, "picker.existing")
        static func pickerServer(_ address: String) -> StoryID { StoryID(.notebook, "picker.server", key: address) }
        package static let serverAddress = StoryID(.notebook, "server.address")
        package static let serverToken = StoryID(.notebook, "server.token")
        static let serverRemember = StoryID(.notebook, "server.remember")
        package static let serverConnect = StoryID(.notebook, "server.connect")
        package static let install = StoryID(.notebook, "picker").part(.install)
        package static let notice = StoryID(.notebook, "notice")
        package static func math(_ tex: String) -> StoryID { StoryID(.notebook, "math", key: tex) }
        package static func mathUnrendered(_ tex: String) -> StoryID { StoryID(.notebook, "math.unrendered", key: tex) }
        package static let noticeRestart = StoryID(.notebook, "notice").part(.reset)
        package static func cell(_ id: String) -> StoryID { StoryID(.notebook, "cell", key: id) }
        package static func run(_ id: String) -> StoryID { StoryID(.notebook, "cell.run", key: id) }
        package static func count(_ id: String) -> StoryID { StoryID(.notebook, "cell.count", key: id) }
        package static func source(_ id: String) -> StoryID { StoryID(.notebook, "cell.source", key: id) }
        package static func editor(_ id: String) -> StoryID { StoryID(.notebook, "cell.editor", key: id) }
        package static func markdown(_ id: String) -> StoryID { StoryID(.notebook, "cell.markdown", key: id) }
        package static func status(_ id: String) -> StoryID { StoryID(.notebook, "cell.status", key: id) }
        package static func edge(_ id: String) -> StoryID { StoryID(.notebook, "cell.edge", key: id) }
        package static func folded(_ id: String) -> StoryID { StoryID(.notebook, "cell.folded", key: id) }
        static func outputsFolded(_ id: String) -> StoryID { StoryID(.notebook, "cell.outputsfolded", key: id) }
        package static func tool(_ id: String, _ action: String) -> StoryID { StoryID(.notebook, "cell.tool.\(action)", key: id) }
        package static func more(_ action: String) -> StoryID { StoryID(.notebook, "more", key: action) }
        package static func insert(_ index: Int, _ kind: String) -> StoryID { StoryID(.notebook, "insert.\(kind)", key: String(index)) }
        package static func output(_ cell: String, _ index: Int) -> StoryID { StoryID(.notebook, "output", key: "\(cell)#\(index)") }
        package static func outputTool(_ cell: String, _ index: Int, _ action: String) -> StoryID {
            StoryID(.notebook, "output.\(action)", key: "\(cell)#\(index)")
        }
        package static let restricted = StoryID(.notebook, "restricted")
        package static let trustToRun = StoryID(.notebook, "restricted.trust")
        package static func runScripts(_ key: String) -> StoryID { StoryID(.notebook, "output.scripts", key: key) }
        package static func input(_ cell: String) -> StoryID { StoryID(.notebook, "cell.input", key: cell) }
        package static func tracebackLink(_ cell: String) -> StoryID { StoryID(.notebook, "traceback.link", key: cell) }
        package enum Find {
            package static let bar = StoryID(.notebook, "find")
            package static let field = StoryID(.notebook, "find").part(.field)
            package static let next = StoryID(.notebook, "find").part(.next)
            package static let previous = StoryID(.notebook, "find").part(.previous)
            package static let close = StoryID(.notebook, "find").part(.close)
            package static func toggle(_ name: String) -> StoryID { StoryID(.notebook, "find.toggle", key: name) }
            package static func scope(_ name: String) -> StoryID { StoryID(.notebook, "find.scope", key: name) }
        }
        package static let outline = StoryID(.notebook, "outline")
        package static func outlineRow(_ id: String) -> StoryID { StoryID(.notebook, "outline.row", key: id) }
        package static let variables = StoryID(.notebook, "variables")
        package static func variable(_ name: String) -> StoryID { StoryID(.notebook, "variables.row", key: name) }
        package static func variableGrid(_ name: String) -> StoryID { StoryID(.notebook, "variables.grid", key: name) }
        package static func paneClose(_ pane: String) -> StoryID { StoryID(.notebook, "pane.close", key: pane) }
    }
}
