import AppKit
import HostClient
import LinkProtocol
import SwiftUI

struct NetworkButton: View {
    let size: CGFloat
    var pane: (open: Bool, toggle: @MainActor () -> Void)?
    @StateObject private var hovered = Local(false)
    @StateObject private var anchor = Held<NSView?>(nil)

    var body: some View {
        let look = Devices.shared.look()
        let open = pane?.open ?? DevicesPopup.openIn(anchor.value?.window)
        Button(action: press) {
            NetGlyph(kind: .net, size: Size.Net.titleGlyph)
                .foregroundStyle(hovered.value || open ? Theme.text : look.dimmed ? Theme.Net.dim : Theme.Net.glyph)
                .frame(width: size, height: size)
                .background(hovered.value || open ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(alignment: .bottomTrailing) {
                    if let dot = look.dot {
                        NetDot(fill: dot.fill, on: hovered.value || open ? Theme.surface : Theme.background).padding(Size.Net.dotInset)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .background(BoxAnchor { view in
            anchor.value = view
            DispatchQueue.main.async {
                NetAnchors.icon(view)
                NetIconStory.drew(look.line, in: view.window)
            }
        })
        .onChange(of: look.line) { _, line in NetIconStory.drew(line, in: anchor.value?.window) }
        .tip(look.line)
        .accessibilityLabel(Text("Devices"))
        .accessibilityValue(Text(look.line))
        .storyID(StoryID.Net.icon, press: press)
    }

    private func press() {
        if let pane { pane.toggle() } else { DevicesPopup.toggle(under: anchor.value) }
    }
}

@MainActor package enum NetIconStory {
    private static var drawn: [ObjectIdentifier: String] = [:]

    static func drew(_ line: String, in window: NSWindow?) {
        guard StoryHost.installed, let window else { return }
        drawn[ObjectIdentifier(window)] = line
    }

    package static func line(in window: NSWindow) -> String? { drawn[ObjectIdentifier(window)] }
}

extension NetIconLook.Dot {
    var fill: NetDot.Fill {
        switch self {
        case .accent: .needsYou
        case .ring: .hollow
        case .dim: .offline
        }
    }
}

struct DevicesPopup: View {
    var pane = false
    var holdKey = "devices"
    @StateObject private var hoveredRow = Local<String?>(nil)
    @StateObject private var renaming = Local<String?>(nil)
    @StateObject private var draft = Local("")
    @StateObject private var menuFor = Local<String?>(nil)
    @StateObject private var anchors = Held<[String: NSView]>([:])
    @StateObject private var addingBox = Local<AddBoxStep?>(nil)
    @FocusState private var renameFocused: Bool

    private var devices: Devices { .shared }

    enum AddBoxStep: Equatable {
        case choices
        case ssh(String)
        case newBox
        case added(String)
    }

    var body: some View {
        let now = Date()
        let picture = devices.picture(now: now)
        devicesFrame(picture, now: now)
        .onAppear {
            DevicesSidebar.hold(holdKey, by: 1)
            if pane { devices.openedPane() }
            devices.net?.readStatus()
            Task { await devices.readLock() }
        }
        .onDisappear {
            DevicesSidebar.hold(holdKey, by: -1)
            if pane { devices.closedPane() }
            devices.nudgeSeen()
        }
        .storyID(pane ? StoryID.Net.panel : StoryID.Net.popup)
    }

    @ViewBuilder
    private func devicesFrame(_ picture: DevicesPicture, now: Date) -> some View {
        if pane {
            VStack(alignment: .leading, spacing: 0) {
                header(picture, now: now)
                ScrollView(.vertical) { rows(picture, now: now).padding(.bottom, Space.xs + 1) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    header(picture, now: now)
                    rows(picture, now: now)
                }
                .padding(.vertical, Space.xs + 1)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: NetPopupRoom.shared.height)
            .frame(width: Size.Net.popupWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .panel(.panel)
            .cornerMarks(Theme.cornerOption)
            .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        }
    }

    private func rows(_ picture: DevicesPicture, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            macRow(picture)
            ForEach(picture.devices) { row in deviceRow(row, now: now) }
            lines(picture, now: now)
            addBox(picture)
            settings(picture)
        }
    }

    private func header(_ picture: DevicesPicture, now: Date) -> some View {
        let adding = picture.addOpen(at: now)
        return HStack(spacing: Space.md) {
            Text(adding ? "Adding devices" : "Devices").font(Theme.Net.line).fontWeight(.medium).foregroundStyle(Theme.text)
            if adding, let until = picture.addUntil { Countdown(until: until) }
            Spacer(minLength: Space.md)
            if adding {
                NetHeaderButton(glyph: .close, lit: true, help: "Stop adding") { devices.closeAddWindow() }
                    .storyID(StoryID.Net.closeAdd, press: { devices.closeAddWindow() })
            } else {
                NetHeaderButton(glyph: .plus, lit: OptionsMenu.shared.openSource == Self.addMenu || addingBox.value != nil, help: "Add device") {
                    plusPressed(picture)
                }
                .background(BoxAnchor { [anchors] view in anchors.value[Self.addMenu] = view })
                .storyID(StoryID.Net.add, press: { plusPressed(picture) })
            }
        }
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.sm)
        .padding(.vertical, Space.xs)
        .frame(minHeight: pane ? Layout.Explorer.header : Size.Net.header)
    }

    private func settings(_ picture: DevicesPicture) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            NetRule()
            tailnetRow(picture)
            if picture.devices.contains(where: { $0.kind == .box }) { updatesRow }
            ForEach(picture.devices.filter { DevicesWords.sshNotNeeded($0) != nil }) { row in
                let hint = DevicesWords.sshNotNeeded(row) ?? ""
                NetLine { Text(hint).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                    .tip(hint)
                    .storyID(StoryID.Net.sshHint(row.id))
            }
        }
    }

    private func tailnetRow(_ picture: DevicesPicture) -> some View {
        let setting = DevicesWords.tailnetSetting(picture)
        return NetSettingRow(
            title: "Kore's tailnet", on: Binding(get: { picture.net != .off }, set: { devices.setOn($0) }), story: StoryID.Net.toggle,
            press: { devices.setOn(picture.net == .off) }
        ) {
            HStack(spacing: Space.sm) {
                if picture.net == .starting || picture.signingIn { NetSpinner() }
                Text(setting.line).lineLimit(1).truncationMode(.middle)
                if let action = setting.action {
                    Text("·")
                    Button(action.title) { tailnetAction(action) }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                        .storyID(StoryID.Net.lineAction, press: { tailnetAction(action) })
                }
            }
        }
        .tip(DevicesWords.macHelp(picture))
        .storyID(StoryID.Net.tailnet)
    }

    private func tailnetAction(_ action: OwnCue.Action) {
        switch action {
        case .signIn: devices.signIn()
        case .cancel: devices.cancelSignIn()
        }
    }

    private var updatesRow: some View {
        @Bindable var updates = BoxUpdates.shared
        return NetSettingRow(title: "Update boxes automatically", on: $updates.keep, story: StoryID.Net.keepBoxes, press: { updates.keep.toggle() }) {
            EmptyView()
        }
    }

    private func macRow(_ picture: DevicesPicture) -> some View {
        NetRowFrame(lit: false) {
            NetGlyph(kind: .mac).foregroundStyle(Theme.Net.glyph)
            NetNameAndDetail(name: picture.macName, detail: DevicesWords.macDetail(picture), dimmed: false)
            Spacer(minLength: 0)
        }
        .tip(DevicesWords.macHelp(picture))
        .storyID(StoryID.Net.row("this-mac"))
    }

    private func deviceRow(_ row: DeviceRow, now: Date) -> some View {
        let dimmed = row.paused || row.needsTailscale || row.status != .connected && row.status != .unknown && row.status != .needsUpdate
        let lit = hoveredRow.value == row.id || menuFor.value == row.id
        let detail = DevicesWords.detail(row, now: now)
        return NetRowFrame(lit: lit) {
            NetGlyph(kind: row.kind.glyph).foregroundStyle(dimmed ? Theme.Net.dim : Theme.Net.glyph)
            if renaming.value == row.id {
                TextField("", text: $draft.value)
                    .textFieldStyle(.plain)
                    .font(Theme.Net.name)
                    .foregroundStyle(Theme.text)
                    .focused($renameFocused)
                    .selectsName(row.name, focused: renameFocused)
                    .frame(width: Size.Net.renameWidth)
                    .onSubmit {
                        devices.rename(row, to: draft.value)
                        renaming.value = nil
                    }
                    .onExitCommand { renaming.value = nil }
                    .onAppear { renameFocused = true }
                    .accessibilityLabel(Text("Name"))
                    .storyID(StoryID.Net.rename(row.id))
            } else {
                NetNameAndDetail(name: row.name, detail: detail, dimmed: dimmed)
            }
            Spacer(minLength: 0)
            if lit {
                NetMoreButton(lit: menuFor.value == row.id, name: row.name) { openMenu(row) }
                    .background(BoxAnchor { [anchors] view in anchors.value[row.id] = view })
            } else if let dot = rowDot(row) {
                NetDot(fill: dot)
            }
        }
        .onHover { inside in
            if inside { hoveredRow.value = row.id } else if hoveredRow.value == row.id { hoveredRow.value = nil }
        }
        .tip(DevicesWords.help(row, hint: false) ?? "")
        .background(BoxAnchor { [anchors] view in anchors.value["row:" + row.id] = view })
        .storyID(StoryID.Net.row(row.id))
        .background {
            Color.clear.storyAction(StoryID.Net.more(row.id)) { openMenu(row) }
            Color.clear.storyAction(StoryID.Net.row(row.id).part(.field)) { startRename(row) }
            Color.clear.storyAction(StoryID.Net.row(row.id).part(.stop)) { devices.setPaused(row, true) }
            Color.clear.storyAction(StoryID.Net.row(row.id).part(.reload)) { devices.setPaused(row, false) }
            Color.clear.storyAction(StoryID.Net.row(row.id).part(.close)) { devices.remove(row) }
            if row.canJoin { Color.clear.storyAction(StoryID.Net.row(row.id).part(.use)) { join(row) } }
            if let page = row.ownPage, let url = URL(string: page) { Color.clear.storyAction(StoryID.Net.row(row.id).part(.signIn)) { devices.openURL(url) } }
        }
    }

    private func rowDot(_ row: DeviceRow) -> NetDot.Fill? {
        guard row.kind == .box, !row.paused, !row.needsTailscale, row.status == .connected || row.status == .needsUpdate else { return nil }
        return .connected
    }

    private func openMenu(_ row: DeviceRow) {
        let more = anchors.value[row.id].flatMap { $0.window == nil ? nil : $0 }
        guard let view = more ?? anchors.value["row:" + row.id], let window = view.window else { return }
        let x = more == nil ? view.bounds.maxX - Size.Net.more : view.bounds.minX
        let point = view.convert(CGPoint(x: x, y: view.isFlipped ? view.bounds.maxY : view.bounds.minY), to: nil)
        var items = row.kind == .mac ? [] : [OptionItem("Rename") { startRename(row) }]
        if row.kind != .mac {
            items.append(row.paused ? OptionItem("Bring online") { devices.setPaused(row, false) } : OptionItem("Take offline") { devices.setPaused(row, true) })
        }
        if row.kind == .phone, row.status == .connected { items.append(OptionItem("Get logs") { devices.fetchLogs(row) }) }
        if row.canJoin { items.append(OptionItem(row.upgradeNote == nil ? "Join KoreNet" : "Try again") { join(row) }) }
        if let page = row.ownPage, let url = URL(string: page) {
            items.append(OptionItem("Sign in ↗") { devices.openURL(url) })
        } else if let own = row.own, !own.signedIn, row.koreTailnet, row.upgradeFix != .relogin {
            items.append(OptionItem("Sign in ↗") { devices.relogin(row) })
        }
        switch row.upgradeFix {
        case .copy(let line)?:
            items.append(OptionItem(line == BoxNetJoin.sudoLine ? "Copy sudo line" : "Copy line") {
                StoryHost.pasteboard.clearContents()
                StoryHost.pasteboard.setString(line, forType: .string)
            })
        case .signIn(let page)?:
            if let url = URL(string: page) { items.append(OptionItem("Sign in ↗") { devices.openURL(url) }) }
        case .relogin?:
            items.append(OptionItem(BoxFix.relogin.title) { devices.relogin(row) })
        case .tryAgain? where !row.canJoin:
            items.append(OptionItem("Try again") { join(row) })
        case .update?, .setUp?, .updateAnyway?, .updateOlder?:
            let fix = row.upgradeFix!
            items.append(OptionItem(fix.title) { Task { await BoxList.shared.act(fix, on: row.id) } })
        default:
            break
        }
        if row.kind == .box, let connection = HostConnection.existing(row.id), connection.isOnline, connection.caps.contains(LayoutExport.authorityCap) {
            items.append(
                BoxLayouts.of(connection).active
                    ? OptionItem("Back to Mac layout") { Task { await BoxLayouts.back(connection, in: window) } }
                    : OptionItem("Lay out windows on \(row.name)") { Task { await BoxLayouts.flip(connection, in: window) } })
        }
        if devices.canForgetSSH(row), let ssh = row.ssh {
            items.append(OptionItem("Forget this SSH route", children: [OptionItem("Forget \(NodeDirectory.sshRoute(ssh))") { devices.forgetSSH(row) }]))
        }
        if !items.isEmpty { items.append(.rule) }
        let forget = DevicesWords.remove(row.name, kind: row.kind, enrolled: row.enrolled)
        items.append(OptionItem("Remove", destructive: true, children: [OptionItem(forget, destructive: true) { devices.remove(row) }]))
        menuFor.value = row.id
        OptionsMenu.shared.show(items, at: point, in: window, source: "devices")
        Task { @MainActor in
            await Observed.until { !OptionsMenu.shared.isOpen }
            if menuFor.value == row.id { menuFor.value = nil }
        }
    }

    private func startRename(_ row: DeviceRow) {
        draft.value = row.name
        renaming.value = row.id
    }

    private func join(_ row: DeviceRow) {
        let window = NetPopupHost.shared.window ?? anchors.value["row:" + row.id]?.window ?? NSApp.keyWindow ?? NSApp.mainWindow
        let anchor = window.flatMap { NetAnchors.icon(in: $0) }
        NetPopupHost.shared.close()
        NetJoinSheet.show(row.id, under: anchor, in: window)
    }

    @ViewBuilder private func lines(_ picture: DevicesPicture, now: Date) -> some View {
        let signatures = picture.net == .running ? devices.signatures : []
        if !picture.pending.isEmpty || !signatures.isEmpty {
            NetRule()
            Text("Waiting").font(Theme.Net.line).foregroundStyle(Theme.secondary)
                .padding(.horizontal, Space.xl)
                .frame(minHeight: Size.Net.subHeader)
            ForEach(picture.pending) { row in pendingRow(row, now: now) }
            ForEach(signatures) { row in signatureRow(row) }
        }
        if picture.helperStops {
            NetRule()
            NetLine {
                Text(KoreNetSwitch.helperStopsLine)
                Text("·")
                Button("Restart") { devices.restartHelper() }.buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                    .storyID(StoryID.Net.lineAction, press: { devices.restartHelper() })
            }
            .storyID(StoryID.Net.line)
        }
        switch picture.net {
        case .off, .starting, .notJoined:
            EmptyView()
        case .stopped, .signedOut:
            NetRule()
            NetLine {
                Text(picture.net == .stopped ? "Tailscale is off on this Mac" : "Tailscale is signed out")
                Text("·")
                Button("Open Tailscale") { devices.openTailscale() }.buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                    .storyID(StoryID.Net.lineAction, press: { devices.openTailscale() })
            }
            .storyID(StoryID.Net.line)
        case .unavailable(let why):
            let action = Devices.unavailable(why)
            NetRule()
            NetLine {
                Text("Kore's tailnet couldn't start")
                Text("·")
                Button { devices.unavailableAction(why) } label: {
                    HStack(spacing: Space.xs) {
                        Text(action.title)
                        if action == .installTailscale { NetGlyph(kind: .external, size: Size.Net.smallGlyph) }
                    }
                }
                .buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                .storyID(StoryID.Net.lineAction, press: { devices.unavailableAction(why) })
            }
            .tip(why)
            .storyID(StoryID.Net.line)
        case .running:
            runningLines(picture, now: now)
        }
    }

    @ViewBuilder private func runningLines(_ picture: DevicesPicture, now: Date) -> some View {
        if let note = devices.logsNote { NetLine { Text(note) } }
        if let note = devices.claimNote { NetLine { Text(note) } }
        ForEach(picture.keyLines, id: \.self) { line in NetLine { Text(line) } }
        ForEach(picture.untold, id: \.self) { line in
            NetLine { Text(line) }.tip("Removed on this Mac. The box drops it the next time it hears from this Mac.")
        }
        ForEach(picture.keptOut, id: \.self) { kept in
            NetLine {
                Text(kept.note.map { kept.line + " · " + $0 } ?? kept.line).lineLimit(2)
                Text("·")
                Button("Allow again") { devices.allowAgain(kept) }.buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                    .storyID(StoryID.Net.allowAgain(kept.device.uuidString.lowercased()), press: { devices.allowAgain(kept) })
            }
            .tip("Removed on \(kept.boxName) itself. Allow again asks for Touch ID; or remove it here too.")
        }
        if picture.addOpen(at: now) {
            NetRule()
            if let joined = picture.joined {
                NetLine {
                    Text(DevicesWords.joined(joined)).lineLimit(1).truncationMode(.middle)
                    Text("·")
                    Button("Done") { devices.closeAddWindow() }.buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                        .storyID(StoryID.Net.joinedDone, press: { devices.closeAddWindow() })
                }
                .storyID(StoryID.Net.joined)
            } else {
                NetLine { NetSpinner(); Text("On the phone or box, choose Join KoreNet") }.storyID(StoryID.Net.searching)
                ForEach(picture.refusals, id: \.name) { refusal in
                    NetLine { Text(refusal.line) }.tip(refusal.help)
                }
                NetAction(title: "Get the phone app", glyph: .external, trailing: false) { devices.getPhoneApp() }
                    .storyID(StoryID.Net.phoneApp, press: { devices.getPhoneApp() })
            }
        } else if picture.lockedOut {
            NetRule()
            NetLine { Text("This Mac waits for a Tailnet Lock signature") }
                .tip("Sign it from a device that holds your lock key")
                .storyID(StoryID.Net.line)
        } else if let expiry = picture.macKeyExpiry, expiry.timeIntervalSince(now) < DevicesPicture.expirySoon {
            NetRule()
            NetLine {
                Text("This Mac's Tailscale key expires " + DevicesWords.expiresIn(expiry, now: now))
                Text("·")
                Button("Renew") { devices.renew() }.buttonStyle(.plain).foregroundStyle(Theme.accent).netHit()
                    .storyID(StoryID.Net.lineAction, press: { devices.renew() })
            }
            .storyID(StoryID.Net.line)
        } else if picture.devices.isEmpty && picture.pending.isEmpty {
            NetLine { Text("No other devices yet") }.storyID(StoryID.Net.line)
        }
    }

    private static let addMenu = "devices-add"

    private func plusPressed(_ picture: DevicesPicture) {
        if addingBox.value != nil { return addingBox.value = nil }
        guard let view = anchors.value[Self.addMenu], let window = view.window else { return }
        let width = Size.Net.addMenuWidth
        let point = view.convert(CGPoint(x: view.bounds.maxX - width, y: view.isFlipped ? view.bounds.maxY : view.bounds.minY), to: nil)
        let items = [
            OptionItem("Add a box", netGlyph: .box) { addingBox.value = .choices },
            OptionItem("Add a phone", netGlyph: .phone) { devices.addPhone() },
        ]
        OptionsMenu.shared.show(items, at: point, in: window, source: Self.addMenu, width: width)
    }

    @ViewBuilder private func addBox(_ picture: DevicesPicture) -> some View {
        switch addingBox.value {
        case nil:
            EmptyView()
        case .choices:
            BoxAddChoicesList(net: picture.net, useSSH: { addingBox.value = .ssh("") }, newBox: { addingBox.value = .newBox }, ready: boxReady) {
                addingBox.value = nil
            }
        case .ssh(let text):
            BoxAliasEntry(
                text: Binding(get: { text }, set: { typed in if case .ssh = addingBox.value { addingBox.value = .ssh(typed) } }),
                story: StoryID.Net.boxField, suggestions: devices.adder.suggestions(text), add: addAlias
            ) { addingBox.value = .choices }
            .padding(.horizontal, Space.xl - Space.xs)
            .padding(.vertical, Space.xxs)
        case .newBox:
            NewBoxBody(ready: boxReady) { addingBox.value = nil }
        case .added(let alias):
            if let note = devices.adder.note(alias) {
                BoxNoteLine(note: note, alias: alias, opened: { NetPopupHost.shared.close() }, act: { await Devices.shared.adder.act($0, on: $1) }, story: StoryID.Net.boxLineAction)
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.xs)
                    .padding(.bottom, Space.xs + 1)
                    .storyID(StoryID.Net.boxLine)
            }
        }
    }

    private func addAlias(_ typed: String) {
        guard let alias = BoxList.alias(typed) else { return }
        addingBox.value = .added(alias)
        devices.adder.addBox(alias)
        devices.changed()
    }

    private func boxReady(_ key: String) {
        devices.adder.addBox(key)
        devices.changed()
        addingBox.value = nil
    }

    private func pendingRow(_ row: PendingRow, now: Date) -> some View {
        let lit = hoveredRow.value == "pending:" + row.id
        return Button { devices.ask(row) } label: {
            NetRowFrame(lit: lit) {
                NetGlyph(kind: row.kind.glyph).foregroundStyle(Theme.Net.glyph)
                Text(row.name).font(Theme.Net.name).foregroundStyle(Theme.text).lineLimit(1)
                Text(DevicesWords.waitingDetail(row, now: now)).font(Theme.Net.detail).foregroundStyle(Theme.tertiary).lineLimit(1)
                Spacer(minLength: 0)
                NetGlyph(kind: .chevron, size: Size.Net.chevron).foregroundStyle(Theme.tertiary)
            }
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredRow.value = "pending:" + row.id } else if hoveredRow.value == "pending:" + row.id { hoveredRow.value = nil }
        }
        .storyID(StoryID.Net.pending(row.id), press: { devices.ask(row) })
    }

    private func signatureRow(_ row: SignatureRow) -> some View {
        let signing = devices.signing.contains(row.nodeKey)
        let failed = devices.signFailed.contains(row.nodeKey)
        return NetRowFrame(lit: false) {
            NetGlyph(kind: row.phone ? .phone : .box).foregroundStyle(Theme.Net.glyph)
            Text(row.name).font(Theme.Net.name).foregroundStyle(Theme.text).lineLimit(1)
            Text(failed ? "couldn't sign · try again" : SignatureRow.detail).font(Theme.Net.detail).foregroundStyle(Theme.tertiary).lineLimit(1)
            Spacer(minLength: 0)
            if signing {
                NetSpinner()
            } else if row.canSign {
                Button(SignatureRow.sign) { Task { await devices.sign(row) } }.buttonStyle(.plain).font(Theme.Net.line).foregroundStyle(Theme.accent)
                    .storyID(StoryID.Net.sign(row.nodeKey), press: { Task { await devices.sign(row) } })
            }
        }
        .tip(row.canSign ? "" : SignatureRow.help)
        .storyID(StoryID.Net.pending(row.nodeKey))
    }

    static func toggle(under anchor: NSView?) {
        if NetPopupHost.shared.isShowing("devices") {
            NetPopupHost.shared.close()
            return
        }
        guard let window = anchor?.window ?? NSApp.keyWindow else { return }
        show(in: window, under: anchor)
    }

    static func showFromMenu() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        if NetPopupHost.shared.isShowing("devices") { return }
        show(in: window, under: NetAnchors.icon(in: window))
    }

    private static func show(in window: NSWindow, under anchor: NSView?) {
        Devices.shared.openedPopup()
        NetPopupHost.shared.show("devices", DevicesPopup(), in: window, under: anchor, edge: edge(of: anchor, in: window)) { Devices.shared.closedPopup() }
    }

    static func edge(of anchor: NSView?, in window: NSWindow) -> NetPopupHost.Edge {
        guard let anchor, anchor.window === window, let content = window.contentView else { return .trailing }
        return content.convert(anchor.bounds, from: anchor).midX < content.bounds.midX ? .leading : .trailing
    }

    static func openIn(_ window: NSWindow?) -> Bool {
        _ = Devices.shared.popupOpen
        return window != nil && NetPopupHost.shared.isShowing("devices") && NetPopupHost.shared.window === window
    }
}

private struct NetNameAndDetail: View {
    let name: String
    let detail: String?
    let dimmed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).font(Theme.Net.name).foregroundStyle(dimmed ? Theme.tertiary : Theme.text).lineLimit(1)
            if let detail { Text(detail).font(Theme.Net.detail).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.tail) }
        }
        .layoutPriority(1)
    }
}

private struct NetSettingRow<Detail: View>: View {
    let title: String
    @Binding var on: Bool
    let story: StoryID
    let press: @MainActor () -> Void
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(Theme.Net.setting).foregroundStyle(Theme.text).lineLimit(1)
                detail.font(Theme.Net.detail).foregroundStyle(Theme.tertiary)
            }
            Spacer(minLength: Space.md)
            Toggle("", isOn: $on)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(Theme.accent)
                .accessibilityLabel(Text(title))
                .storyID(story, press: press)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.xxs + 1)
        .frame(maxWidth: .infinity, minHeight: Size.Net.row, alignment: .leading)
    }
}

private struct NetRowFrame<Content: View>: View {
    let lit: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: Space.md + 1) { content }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.xxs + 1)
            .frame(maxWidth: .infinity, minHeight: Size.Net.row, alignment: .leading)
            .background(lit ? Theme.Net.rowLit : .clear)
            .contentShape(Rectangle())
    }
}

private struct NetLine<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: Space.sm) { content }
            .font(Theme.Net.line)
            .foregroundStyle(Theme.tertiary)
            .lineLimit(1)
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.xs + 1)
    }
}

private struct NetAction: View {
    let title: String
    let glyph: NetGlyph.Kind
    let trailing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                if !trailing { NetGlyph(kind: glyph, size: Size.Net.smallGlyph) }
                Text(title).font(Theme.Net.line)
                if trailing { NetGlyph(kind: glyph, size: Size.Net.smallGlyph) }
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.xxs + 1)
            .frame(maxWidth: .infinity, minHeight: Size.Net.line, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct NetRule: View {
    var body: some View { Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.xs + 1) }
}

private struct NetHeaderButton: View {
    let glyph: NetGlyph.Kind
    let lit: Bool
    let help: String
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            NetGlyph(kind: glyph)
                .foregroundStyle(lit || hovered.value ? Theme.text : Theme.secondary)
                .frame(width: Size.Net.headerButton, height: Size.Net.headerButton)
                .background(lit || hovered.value ? Theme.Net.rowLit : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .popupAwareHelp(help)
        .accessibilityLabel(Text(help))
    }
}

private struct NetMoreButton: View {
    let lit: Bool
    let name: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            NetGlyph(kind: .more)
                .foregroundStyle(lit ? Theme.text : Theme.secondary)
                .frame(width: Size.Net.more, height: Size.Net.more)
                .background(lit ? Theme.Net.moreLit : .clear, in: RoundedRectangle(cornerRadius: Radius.chip - 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -Space.sm)
        .accessibilityLabel(Text("More for \(name)"))
    }
}

struct Countdown: View {
    let until: Date

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let left = max(0, Int(until.timeIntervalSince(context.date).rounded(.up)))
            Text("\(left / 60):" + String(format: "%02d", left % 60))
                .font(Theme.Net.line)
                .monospacedDigit()
                .foregroundStyle(Theme.accent)
                .onChange(of: left == 0) { _, over in if over { Devices.shared.changed() } }
                .accessibilityLabel(Text("\(left / 60) min \(left % 60) s left"))
                .storyID(StoryID.Net.countdown)
        }
    }
}

@MainActor
package enum DevicesPopupPlace {
    package static func showsUnderIcon(in window: NSWindow) -> Bool {
        guard NetPopupHost.shared.isShowing("devices"), NetPopupHost.shared.window === window, let popup = NetPopupHost.shared.frame,
              let icon = NetAnchors.icon(in: window), let content = window.contentView
        else { return false }
        let under = content.convert(icon.bounds, from: icon)
        let lined = abs(popup.minX - under.minX) < 1 || abs(popup.maxX - under.maxX) < 1
        let below = content.isFlipped ? popup.minY >= under.maxY : popup.maxY <= under.minY
        return lined && below
    }
}

extension View {
    func netHit() -> some View { frame(minHeight: Size.Net.line).contentShape(Rectangle()) }
}
