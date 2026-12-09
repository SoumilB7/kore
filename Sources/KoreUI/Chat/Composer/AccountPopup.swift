import AppKit
import HostClient
import KoreCore
import Observation
import src
import SwiftUI

@MainActor @Observable
final class AccountState {
    enum Editor: Equatable {
        case key
        case login
        case platform(ClaudeSettings.Platform)
    }

    enum Palette: Equatable {
        case methods
        case add
        case login(String?)
    }

    private(set) var isOpen = false
    private(set) var askingSignOut = false
    struct MoveAsk: Equatable {
        let login: String?
        let box: String
    }
    private(set) var askingMove: MoveAsk?
    private(set) var copied = false
    private(set) var palette: Palette?
    private(set) var disclosed: Set<String> = []
    private(set) var editor: Editor?
    private(set) var formPicker: String?
    var form = PlatformForm()
    private(set) var saving = false
    private(set) var formError: String?
    var filled: Set<String> = []
    @ObservationIgnored private(set) var provider = ""
    @ObservationIgnored private(set) var folder = FileManager.default.homeDirectoryForCurrentUser
    @ObservationIgnored private var aim = AccountStore.Aim.active
    @ObservationIgnored private var askedAt: TimeInterval = 0
    @ObservationIgnored private var copiedTimer: Task<Void, Never>?

    @ObservationIgnored private(set) var store: AccountStore = .shared

    func open(provider: String, folder: URL, store: AccountStore = .shared) {
        self.provider = provider
        self.folder = folder
        self.store = store
        isOpen = true
        (askingSignOut, copied, palette, editor, formPicker, formError, filled) = (false, false, nil, nil, nil, nil, [])
        askingMove = nil
        store.dismissOutcome(provider)
        if store.flow(provider)?.step.live != true { Task { await store.refresh(provider) } }
        if !store.onBox {
            LoginMoves.shared.clearFailures()
            LoginMoves.shared.settle()
            LoginMoves.shared.lookAgain()
            LoginMoves.shared.check()
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        (askingSignOut, palette, editor, formPicker, formError, filled) = (false, nil, nil, nil, nil, [])
        store.dismissOutcome(provider)
    }

    func stepBack() -> Bool {
        if formPicker != nil {
            formPicker = nil
            return true
        }
        if palette != nil {
            palette = nil
            return true
        }
        if editor != nil, !saving {
            closeEditor()
            return true
        }
        guard askingSignOut else { return false }
        askingSignOut = false
        return true
    }

    var isEditing: Bool {
        switch editor {
        case .platform: true
        case .login: store.acceptsSignInInput(provider)
        case .key: showsKeyField || store.flow(provider)?.step == .signingIn
        case nil: false
        }
    }

    func enterSignInCode() {
        guard store.acceptsSignInInput(provider) else { return }
        palette = nil
        editor = .login
        store.openManualSignIn(provider)
    }

    func useDeviceCode() {
        closeEditor()
        Task { await store.useDeviceCode(provider, in: folder) }
    }

    var showsKeyField: Bool {
        guard editor == .key else { return false }
        switch store.flow(provider)?.step {
        case nil, .keyFailed: return true
        default: return false
        }
    }

    func askSignOut() {
        askingSignOut = true
        askedAt = ProcessInfo.processInfo.systemUptime
    }

    func cancelSignOut() { askingSignOut = false }

    var confirmable: Bool { ProcessInfo.processInfo.systemUptime - askedAt >= NSEvent.doubleClickInterval }

    func signOut() {
        guard askingSignOut, confirmable else { return }
        askingSignOut = false
        store.signOut(provider)
    }

    func signIn(_ method: SignInMethod? = nil) {
        let aim: AccountStore.Aim =
            switch palette {
            case .add: .new
            case .login(let id): store.isActive(provider, id) ? .active : .login(id)
            case .methods, nil: .active
            }
        start(method, aim: aim)
    }

    func tryAgain() { start(nil, aim: aim) }

    private func start(_ method: SignInMethod?, aim: AccountStore.Aim) {
        askingSignOut = false
        palette = nil
        guard let method = method ?? store.currentMethod(provider) else { return }
        self.aim = aim
        if method.opensEditor { return openEditor(method) }
        closeEditor()
        if aim == .new {
            store.addLogin(provider, method: method, in: folder)
        } else {
            store.signIn(provider, method: method, in: folder, aim: aim)
        }
    }

    var addsLogins: Bool {
        guard !store.onBox || store.addsOnBox(provider), case .signedIn = store.status(provider) else { return false }
        return !store.logins(provider).isEmpty
    }

    func toggleAdd() {
        askingSignOut = false
        let items = store.addMenu(provider)
        if palette != .add, items.count == 1, let method = items[0].method { return start(method, aim: .new) }
        (palette, disclosed) = (palette == .add ? nil : .add, [])
        if palette == .add { UILog.event("account-add-open", ["cli": provider]) }
    }

    func toggleLoginMenu(_ id: String?) {
        askingSignOut = false
        (palette, disclosed) = (palette == .login(id) ? nil : .login(id), [])
        if palette == .login(id) { UILog.event("account-login-menu", ["cli": provider, "login": AccountStore.loginKey(id)]) }
    }

    var removable: AccountStore.Login? {
        guard !store.onBox, case .login(let id?) = palette else { return nil }
        return store.logins(provider).first { $0.id == id && !$0.active && $0.onBox == nil }
    }

    func hasLoginMenu(_ login: AccountStore.Login) -> Bool {
        if !store.onBox, case .moving = LoginMoves.shared.line(provider, login.id) { return false }
        if !store.onBox, login.onBox != nil || LoginMoves.shared.alsoOn(provider, login.id) != nil { return true }
        return !store.loginMenu(provider, login.id).isEmpty || (!store.onBox && login.id != nil && !login.active)
            || (!store.onBox && !LoginMoves.shared.targets(provider).isEmpty)
    }

    func switchLogin(_ id: String?, _ pick: LoginPick) {
        palette = nil
        store.switchLogin(provider, to: id, pick)
    }

    func removeLogin(_ id: String) {
        palette = nil
        store.removeLogin(provider, id)
    }

    private func openEditor(_ method: SignInMethod) {
        guard store.flow(provider)?.step.live != true else { return }
        store.dismissOutcome(provider)
        (formError, filled) = (nil, [])
        switch method.mechanism {
        case .platform(let platform):
            form.seed(
                platform, settings: ClaudeSettingsStore.read(), environment: ProcessInfo.processInfo.environment,
                profiles: platform == .bedrock ? AWSProfiles.read() : form.profiles)
            editor = .platform(platform)
        default:
            editor = .key
        }
    }

    func closeEditor() {
        guard editor != nil else { return }
        (editor, formPicker, formError, filled) = (nil, nil, nil, [])
        if case .keyFailed = store.flow(provider)?.step { store.dismissOutcome(provider) }
    }

    func submitKey(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        filled = []
        store.useKey(provider, key, aim: aim) { [weak self] landed in
            if landed, self?.editor == .key { self?.editor = nil }
        }
    }

    func editedKey(filled: Bool) {
        self.filled = filled ? ["key"] : []
        if filled, case .keyFailed = store.flow(provider)?.step { store.dismissOutcome(provider) }
    }

    func editedForm() { formError = nil }

    func toggleFormPicker(_ name: String) { formPicker = formPicker == name ? nil : name }

    func foldFormPicker() { formPicker = nil }

    func setup(_ platform: ClaudeSettings.Platform, _ secrets: PlatformForm.Secrets) -> ClaudeSettings.Setup? {
        form.setup(platform, secrets: secrets, saved: ClaudeSettingsStore.read().object("env"))
    }

    func save(_ platform: ClaudeSettings.Platform, _ secrets: PlatformForm.Secrets) {
        guard !saving, let setup = setup(platform, secrets) else { return }
        (saving, formError, filled) = (true, nil, [])
        store.save(provider, setup) { [weak self] reason in
            guard let self else { return }
            saving = false
            if let reason {
                formError = AccountText.saveFailed(reason)
            } else if editor == .platform(platform) {
                editor = nil
            }
        }
    }

    func cancel() { store.cancel(provider) }

    func copy(_ text: String) {
        store.copy(text)
        copied = true
        copiedTimer?.cancel()
        copiedTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }

    var hasMenu: Bool { store.methods(provider).count > 1 }

    var methodsOpen: Bool { palette == .methods }

    func toggleMethods() {
        askingSignOut = false
        (palette, disclosed) = (palette == .methods ? nil : .methods, [])
    }

    func toggleGroup(_ title: String) {
        if disclosed.contains(title) { disclosed.remove(title) } else { disclosed.insert(title) }
    }

    var methodsShown: [MethodMenuItem]? {
        switch palette {
        case .methods: store.menu(provider)
        case .add: store.addMenu(provider)
        case .login(let id):
            if !store.onBox, store.logins(provider).first(where: { $0.id == id })?.onBox != nil || LoginMoves.shared.alsoOn(provider, id) != nil { [] }
            else { store.loginMenu(provider, id) }
        case nil: nil
        }
    }

    struct MoveRow {
        let title: String
        var hint: String?
        var enabled = true
        let action: @MainActor () -> Void
    }

    var moveRows: [MoveRow] {
        guard !store.onBox, case .login(let id) = palette, let login = store.logins(provider).first(where: { $0.id == id }) else { return [] }
        let moves = LoginMoves.shared
        switch moves.line(provider, id) {
        case .moving?, .signingIn?: return []
        case .failed?, nil: break
        }
        let copies = LoginMoves.copies(provider)
        if login.onBox != nil { return [MoveRow(title: copies ? "Move back here" : "Sign in here") { [weak self] in self?.moveBack(id) }] }
        if let box = moves.alsoOn(provider, id) {
            let name = moves.placeName(box)
            return [
                MoveRow(title: "Keep here") { [weak self] in self?.keep(id, here: true) },
                MoveRow(title: "Keep on \(name)") { [weak self] in self?.keep(id, here: false) },
            ]
        }
        return moves.targets(provider).map { target in
            MoveRow(title: copies ? "Move to \(target.name)" : "Sign in on \(target.name)", hint: target.why, enabled: target.why == nil) { [weak self] in
                self?.move(id, to: target.key)
            }
        }
    }

    private func others(_ id: String?) -> [AccountStore.Login] {
        store.logins(provider).filter { $0.id != id && $0.onBox == nil && !$0.signedOut }
    }

    func move(_ id: String?, to box: String) {
        palette = nil
        let active = CLIProfiles.active(provider) == id
        if active, others(id).isEmpty, LoginMoves.copies(provider) { return askingMove = MoveAsk(login: id, box: box) }
        LoginMoves.shared.move(provider, id, to: box, fallback: active ? .some(others(id).first?.id) : nil)
    }

    func confirmMove() {
        guard let ask = askingMove else { return }
        askingMove = nil
        LoginMoves.shared.move(provider, ask.login, to: ask.box, fallback: .some(nil))
    }

    func cancelMove() { askingMove = nil }

    func moveBack(_ id: String?) {
        palette = nil
        LoginMoves.shared.moveBack(provider, id)
    }

    func keep(_ id: String?, here: Bool) {
        palette = nil
        LoginMoves.shared.keep(provider, id, here: here)
    }

    var identity: AccountIdentity? {
        if case .signedIn(let identity) = store.status(provider) { identity } else { nil }
    }

    func signOutSubject(product: String) -> String {
        guard let identity, identity.isKoreSetting, identity.platform != nil else { return product }
        return AccountText.header(identity)
    }

    func lines(product: String) -> [String] {
        if case .platform(let platform) = editor {
            let typed = filled.contains(PlatformForm.Secret.foundryKey.rawValue)
            let footer = saving ? AccountText.saving : formError ?? form.caption(platform, keyTyped: typed)
            return [platform.name] + form.lines(platform, filled: filled) + [footer]
        }
        switch store.status(provider) {
        case .signedIn(let identity):
            let shows = identity.changeable || store.flow(provider) != nil || editor != nil
            let row: [String] = shows ? rowWords(product: product, signedIn: true) : [AccountText.cantChange]
            return [AccountText.header(identity), AccountText.caption(identity)] + row
        case .signedOut:
            return rowWords(product: product, signedIn: false)
        case .unknown:
            return []
        case .unreadable(let reason):
            return [AccountText.readFailed(product, reason)]
        }
    }

    private func rowWords(product: String, signedIn: Bool) -> [String] {
        if askingSignOut { return [AccountText.askSignOut(signOutSubject(product: product))] }
        if showsKeyField {
            let field = "API key: " + (filled.contains("key") ? "••••" : "")
            if case .keyFailed(let reason) = store.flow(provider)?.step { return [field, AccountText.signInFailed(reason)] }
            return [field]
        }
        guard let step = store.flow(provider)?.step else { return signedIn ? [] : [AccountText.signedOut(product)] }
        return [AccountRow.words(step)]
    }
}

struct AccountPopup: View {
    let chat: Chat
    let state: AccountState
    var room: CGFloat?
    private var store: AccountStore { state.store }
    private var product: String { chat.provider.usage.product }

    var body: some View {
        ComposerPopup(
            chat: chat, id: StoryID.Composer.account, room: room, isOpen: { state.isOpen }, stepBack: { state.stepBack() }, close: { state.close() },
            editing: { state.isEditing }
        ) {
            if case .platform(let platform) = state.editor {
                PlatformFormView(state: state, platform: platform)
                    .transition(.opacity.animation(Motion.fade))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if let items = state.methodsShown {
                        MethodList(state: state, items: items)
                        Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.sm)
                    }
                    content
                        .onChange(of: store.acceptsSignInInput(chat.provider.id)) { _, accepting in
                            if !accepting, state.editor == .login { state.closeEditor() }
                        }
                    if store.acceptsSignInInput(chat.provider.id) {
                        LoginFallback(state: state, provider: chat.provider.id, serial: store.signInSerial(chat.provider.id))
                            .id(store.signInSerial(chat.provider.id))
                            .padding(.top, Space.sm)
                    }
                }
                .transition(.opacity.animation(Motion.fade))
            }
        }
    }

    @ViewBuilder private var content: some View {
        let provider = chat.provider.id
        switch store.status(provider) {
        case .signedIn(let identity) where !store.logins(provider).isEmpty:
            loginList(identity)
        case .unknown where store.logins(provider).count > 1:
            loginList(nil)
        case .signedOut where store.logins(provider).count > 1:
            loginList(nil, signedIn: false)
        case .signedIn(let identity):
            VStack(alignment: .leading, spacing: 0) {
                header(AccountText.header(identity), menu: identity.changeable && !store.logins(provider).isEmpty)
                let reach = state.askingSignOut ? signOutReach : nil
                let caption = reach ?? AccountText.caption(identity)
                Text(caption)
                    .font(TextStyle.caption)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .tip(caption)
                if identity.changeable || store.flow(provider) != nil || state.editor != nil {
                    row(signedIn: true).padding(.top, Space.sm)
                } else {
                    Text(AccountText.cantChange)
                        .font(TextStyle.caption)
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .tip(AccountText.cantChange)
                        .padding(.top, Space.sm)
                }
            }
        case .signedOut:
            row(signedIn: false)
        case .unknown:
            VStack(alignment: .leading, spacing: 0) {
                header(" ")
                Text(" ").font(TextStyle.caption)
                Color.clear.frame(height: Size.usageResetRow).padding(.top, Space.sm)
            }
        case .unreadable(let reason):
            Text(AccountText.readFailed(product, reason))
                .font(TextStyle.label)
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func loginList(_ identity: AccountIdentity?, signedIn: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.sm) {
                Text("\(chat.provider.name) logins").font(TextStyle.label).foregroundStyle(Theme.secondary).lineLimit(1)
                PrivacyButton()
                Spacer(minLength: 0)
            }
            .frame(minHeight: Size.MessageActions.button)
            .padding(.bottom, Space.xs)
            LoginList(state: state, provider: chat.provider.id, identity: identity)
            Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.sm)
            row(signedIn: signedIn)
        }
    }

    private func header(_ title: String, menu: Bool = false) -> some View {
        let email = state.identity?.email.map { $0 == title } ?? false
        let shown = email ? AccountPrivacy.shared.shown(title) : title
        return HStack(spacing: Space.md) {
            Text(shown)
                .font(TextStyle.title)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .tip(shown)
            if email { PrivacyButton() }
            Spacer(minLength: 0)
            if store.status(chat.provider.id) == .unknown, store.isReading(chat.provider.id) {
                SpinningArc().frame(width: Size.spinner, height: Size.spinner)
            } else if menu {
                LoginMenuButton(state: state, login: CLIProfiles.active(chat.provider.id))
            }
        }
        .frame(minHeight: Size.MessageActions.button)
    }

    @ViewBuilder private func row(signedIn: Bool) -> some View {
        let flow = store.flow(chat.provider.id)
        VStack(alignment: .leading, spacing: 0) {
            AccountRow(state: state, flow: flow, signedIn: signedIn, product: product, provider: chat.provider.id)
            if let caption = caption(flow, signedIn: signedIn) {
                Text(caption.words)
                    .font(TextStyle.caption)
                    .foregroundStyle(caption.danger ? Theme.danger : Theme.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .tip(caption.words)
                    .transition(.opacity.animation(Motion.fade))
            }
        }
    }

    private var signOutReach: String {
        AccountText.signOutCaption(working: store.workingChats(chat.provider.id), setting: state.identity?.isKoreSetting == true)
    }

    private func caption(_ flow: AccountStore.Flow?, signedIn: Bool) -> (words: String, danger: Bool)? {
        let provider = chat.provider.id
        if state.askingSignOut {
            return signedIn && store.logins(provider).count < 2 ? nil : (signOutReach, false)
        }
        if state.showsKeyField {
            if case .keyFailed(let reason) = flow?.step { return (AccountText.signInFailed(reason), true) }
            return (AccountText.keyCaption(provider), false)
        }
        guard let flow else { return nil }
        if flow.step == .terminal { return (AccountText.terminalCaption(flow.method), false) }
        guard signedIn, flow.switching else { return nil }
        switch flow.step {
        case .starting, .browser, .code: return AccountText.switchCaption(working: store.workingChats(provider)).map { ($0, false) }
        default: return nil
        }
    }
}

private struct AccountRow: View {
    let state: AccountState
    let flow: AccountStore.Flow?
    let signedIn: Bool
    let product: String
    let provider: String

    static func words(_ step: AccountStore.Step) -> String {
        switch step {
        case .starting: AccountText.starting
        case .browser: AccountText.browser
        case .code(let code, _): "Enter \(code)"
        case .terminal: AccountText.terminal
        case .refreshing: AccountText.refreshing
        case .signingIn: AccountText.signingIn
        case .signingOut: AccountText.signingOut
        case .signedIn: AccountText.signedIn
        case .switched: AccountText.switched
        case .same: AccountText.same
        case .refreshed: AccountText.refreshed
        case .saved: AccountText.saved
        case .signedOutOf(let name): AccountText.signedOutOf(name)
        case .failed(let reason), .keyFailed(let reason): AccountText.signInFailed(reason)
        case .refreshFailed(let reason): AccountText.refreshFailed(reason)
        case .signOutFailed(let reason): AccountText.signOutFailed(reason)
        case .timedOut: AccountText.timedOut
        }
    }

    private var key: String {
        if state.askingSignOut { return "ask" }
        if state.showsKeyField { return "key" }
        guard let step = flow?.step else { return signedIn ? "in" : "out" }
        return Self.words(step)
    }

    var body: some View {
        let id = StoryID.Composer.account
        HStack(spacing: Space.md) {
            if state.askingSignOut {
                Text(AccountText.askSignOut(state.signOutSubject(product: product)))
                    .foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Button("Yes, sign out") { state.signOut() }
                    .smallButton(prominent: true)
                    .storyID(id.part(.allow))
                    .tabStop(id.part(.allow)) { state.signOut() }
                Button("No, go back") { state.cancelSignOut() }
                    .smallButton()
                    .storyID(id.part(.cancel))
                    .tabStop(id.part(.cancel), after: id.part(.signOut)) { state.cancelSignOut() }
            } else if state.showsKeyField {
                KeyField(state: state, provider: provider)
            } else if let step = flow?.step {
                flowLine(step, id: id)
            } else if signedIn {
                Spacer(minLength: 0)
                HStack(spacing: Space.sm) {
                    if state.addsLogins {
                        Button("Add account") { state.toggleAdd() }
                            .smallButton()
                            .storyID(id.part(.switch))
                            .tabStop(id.part(.switch)) { state.toggleAdd() }
                    } else if state.store.signInOffered(provider) {
                        Button("Switch account") { state.signIn() }
                            .smallButton()
                            .storyID(id.part(.switch))
                            .tabStop(id.part(.switch)) { state.signIn() }
                        if state.hasMenu { MethodMenuButton(state: state).storyID(id.part(.method)) }
                    }
                }
                if state.store.signOutOffered(provider) {
                    Button("Sign out") { state.askSignOut() }
                        .smallButton()
                        .storyID(id.part(.signOut))
                        .tabStop(id.part(.signOut), after: id.part(.cancel)) { state.askSignOut() }
                }
            } else {
                Text(AccountText.signedOut(product))
                    .font(TextStyle.label)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if state.store.signInOffered(provider) { signInControl("Sign in", id: id) { state.signIn() } }
            }
        }
        .font(TextStyle.label)
        .foregroundStyle(Theme.secondary)
        .id(key)
        .transition(.opacity.animation(Motion.fade))
        .padding(.horizontal, state.askingSignOut ? Space.sm : 0)
        .frame(maxWidth: .infinity, minHeight: Size.usageResetRow, maxHeight: Size.usageResetRow, alignment: .leading)
        .hoverFill(state.askingSignOut, Theme.Row.selected(.surface))
        .padding(.horizontal, state.askingSignOut ? -Space.sm : 0)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func flowLine(_ step: AccountStore.Step, id: StoryID) -> some View {
        switch step {
        case .starting, .terminal, .refreshing:
            spinning(Self.words(step))
            cancel(id)
        case .browser(let url):
            spinning(AccountText.browser)
            Button(state.copied ? "Copied" : "Copy link") { state.copy(url.absoluteString) }
                .smallButton()
                .storyID(id.part(.copy))
                .tabStop(id.part(.copy)) { state.copy(url.absoluteString) }
            cancel(id)
        case .code(let code, _):
            HStack(spacing: Space.xs) {
                Text("Enter")
                Text(code).font(TextStyle.code).foregroundStyle(Theme.text).textSelection(.enabled)
            }
            .lineLimit(1)
            .tip(AccountText.deviceHelp)
            Spacer(minLength: 0)
            Button(state.copied ? "Copied" : "Copy code") { state.copy(code) }
                .smallButton()
                .storyID(id.part(.copy))
                .tabStop(id.part(.copy)) { state.copy(code) }
            cancel(id)
        case .signingIn, .signingOut:
            spinning(Self.words(step))
        case .signedIn, .switched, .same, .refreshed, .saved, .signedOutOf:
            let words = Self.words(step)
            HStack(spacing: Space.xs) {
                Image(systemName: "checkmark").font(Glyph.chevron)
                Text(words).lineLimit(1).truncationMode(.tail)
            }
            .tip(step == .same ? AccountText.sameHelp : words)
            Spacer(minLength: 0)
        case .failed, .keyFailed, .refreshFailed:
            let words = Self.words(step)
            Text(words).foregroundStyle(Theme.danger).lineLimit(1).truncationMode(.tail).tip(words)
            Spacer(minLength: 0)
            signInControl("Try again", id: id) { state.tryAgain() }
        case .signOutFailed:
            let words = Self.words(step)
            Text(words).foregroundStyle(Theme.danger).lineLimit(1).truncationMode(.tail).tip(words)
            Spacer(minLength: 0)
        case .timedOut:
            Text(AccountText.timedOut).lineLimit(1)
            Spacer(minLength: 0)
            signInControl("Try again", id: id) { state.tryAgain() }
        }
    }

    private func spinning(_ words: String) -> some View {
        HStack(spacing: Space.xs) {
            SpinningArc().frame(width: Size.spinner, height: Size.spinner)
            Text(words).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
    }

    private func cancel(_ id: StoryID) -> some View {
        Button("Cancel") { state.cancel() }
            .smallButton()
            .storyID(id.part(.cancel))
            .tabStop(id.part(.cancel)) { state.cancel() }
    }

    private func signInControl(_ title: String, id: StoryID, action: @escaping @MainActor () -> Void) -> some View {
        HStack(spacing: Space.sm) {
            Button(title, action: action)
                .smallButton(prominent: true)
                .storyID(id.part(.signIn))
                .tabStop(id.part(.signIn), action: action)
            if state.hasMenu { MethodMenuButton(state: state).storyID(id.part(.method)) }
        }
    }
}

private struct KeyField: View {
    let state: AccountState
    let provider: String
    @StateObject private var key = Local("")
    @FocusState private var focused: Bool

    var body: some View {
        let id = StoryID.Composer.account
        SecureField("", text: $key.value, prompt: Text(AccountText.keyPrompt(provider)).foregroundStyle(Theme.tertiary))
            .focused($focused)
            .fieldWell(focused: focused)
            .storyID(StoryID.Composer.accountField("key"))
            .onSubmit(submit)
            .onChange(of: key.value) { _, new in
                let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != new { key.value = trimmed }
                state.editedKey(filled: !trimmed.isEmpty)
            }
            .onAppear { focused = true }
        Button("Sign in", action: submit)
            .smallButton(prominent: true)
            .disabled(key.value.isEmpty)
            .storyID(id.part(.signIn))
        Button("Cancel") {
            key.value = ""
            state.closeEditor()
        }
        .smallButton()
        .storyID(id.part(.cancel))
    }

    private func submit() {
        let sent = key.value
        guard !sent.isEmpty else { return }
        key.value = ""
        state.submitKey(sent)
    }
}

private struct MethodMenuButton: View {
    let state: AccountState

    var body: some View {
        IconButton(
            symbol: "chevron.down", kind: .mini, font: Glyph.chevron, isOn: state.methodsOpen, help: "Sign-in method"
        ) { state.toggleMethods() }
            .tabStop(StoryID.Composer.account.part(.method)) { state.toggleMethods() }
    }
}

private struct MethodList: View {
    let state: AccountState
    let items: [MethodMenuItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let open = state.disclosed.contains(item.title)
                let press: @MainActor @Sendable () -> Void = { if let method = item.method { state.signIn(method) } else { state.toggleGroup(item.title) } }
                MethodRow(item: item, depth: 0, open: open, action: press)
                    .storyID(StoryID.Composer.accountMethod(item.title))
                    .tabStop(StoryID.Composer.accountMethod(item.title), action: press)
                if item.method == nil, open {
                    ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                        let path = item.title + "/" + child.title
                        let press: @MainActor @Sendable () -> Void = { if let method = child.method { state.signIn(method) } }
                        MethodRow(item: child, depth: 1, open: false, action: press)
                            .storyID(StoryID.Composer.accountMethod(path))
                            .tabStop(StoryID.Composer.accountMethod(path), action: press)
                    }
                }
            }
            ForEach(Array(state.moveRows.enumerated()), id: \.offset) { _, row in
                let press: @MainActor @Sendable () -> Void = { if row.enabled { row.action() } }
                MethodRow(title: row.title, hint: row.hint, action: press)
                    .opacity(row.enabled ? 1 : 0.45)
                    .tip(row.hint ?? "")
                    .storyID(StoryID.Composer.accountMethod(row.title))
                    .tabStop(StoryID.Composer.accountMethod(row.title), action: press)
            }
            if let login = state.removable, let id = login.id {
                let title = login.duplicate ? AccountText.removeDuplicate : AccountText.remove
                let press: @MainActor @Sendable () -> Void = { state.removeLogin(id) }
                MethodRow(title: title, action: press)
                    .storyID(StoryID.Composer.accountMethod(title))
                    .tabStop(StoryID.Composer.accountMethod(title), action: press)
            }
        }
    }
}

private struct MethodRow: View {
    let title: String
    var hint: String?
    var depth = 0
    var open: Bool?
    var checked = false
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    init(item: MethodMenuItem, depth: Int, open: Bool, action: @escaping () -> Void) {
        (title, hint, self.depth, self.action) = (item.title, item.hint, depth, action)
        self.open = item.method == nil ? open : nil
        checked = item.checked && item.method != nil
    }

    init(title: String, hint: String? = nil, action: @escaping () -> Void) { (self.title, self.hint, self.action) = (title, hint, action) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(TextStyle.body).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                    if let hint {
                        Text(hint).font(TextStyle.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: Space.md)
                if let open {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(Glyph.chevron).foregroundStyle(Theme.secondary)
                } else if checked {
                    Image(systemName: "checkmark").font(TextStyle.label).foregroundStyle(Theme.accent)
                }
            }
            .padding(.leading, Space.lg + CGFloat(depth) * Size.Picker.indent)
            .padding(.trailing, Space.lg)
            .frame(maxWidth: .infinity, minHeight: Size.Picker.method, alignment: .leading)
            .hoverFill(hovered.value, Theme.Row.hover(.surface))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

private struct LoginMenuButton: View {
    let state: AccountState
    let login: String?

    var body: some View {
        let id = StoryID.Composer.accountLogin(AccountStore.loginKey(login)).part(.method)
        IconButton(
            symbol: "ellipsis", kind: .mini, font: Glyph.chevron, isOn: state.palette == .login(login), highlightsOnHover: false,
            help: "Account options"
        ) { state.toggleLoginMenu(login) }
            .storyID(id)
            .tabStop(id) { state.toggleLoginMenu(login) }
    }
}

private struct LoginList: View {
    let state: AccountState
    let provider: String
    let identity: AccountIdentity?
    @StateObject private var hovered = Local<String?>(nil)
    private var store: AccountStore { state.store }

    var body: some View {
        let logins = store.logins(provider)
        let keys = logins.map { LoginUsage.Key(provider, $0, generation: store.generation(provider)) }
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let usages = keys.map { store.loginUsage.state($0) }
            let labelWidth = LoginMeters.labelWidth(usages, now: context.date)
            VStack(alignment: .leading, spacing: Space.md) {
                ForEach(Array(logins.enumerated()), id: \.element.id) { index, login in
                    let key = AccountStore.loginKey(login.id)
                    let line = caption(login)
                    LoginRow(
                        state: state, login: login, caption: line.text, warn: line.warn, point: line.point, plan: login.active ? identity?.plan : nil,
                        reading: login.active && identity == nil && store.status(provider) == .unknown,
                        usage: usages[index], usageKey: keys[index], now: context.date, labelWidth: labelWidth,
                        hovered: hovered.value == key) { on in
                        if on { hovered.value = key } else if hovered.value == key { hovered.value = nil }
                    }
                }
            }
        }
        .padding(.horizontal, -Space.sm)
        .task(id: keys) { await store.loginUsage.show(keys) }
    }

    private func caption(_ login: AccountStore.Login) -> (text: String?, warn: Bool, point: Bool) {
        if !store.onBox {
            switch LoginMoves.shared.line(provider, login.id) {
            case .moving(let box): return (login.onBox != nil ? "Moving back here…" : "Moving to \(box)…", false, false)
            case .signingIn(let box): return ("Signing in on \(box): paste the page's code in its agents popup", false, false)
            case .failed(let words): return (words, true, false)
            case nil: break
            }
            if let box = LoginMoves.shared.alsoOn(provider, login.id) {
                return ("Also on \(LoginMoves.shared.placeName(box)): one will be logged out", true, true)
            }
        }
        let main = login.id == nil ? (store.onBox ? "Default" : "Main") : nil
        let state =
            login.onBox.map { "On " + (store.onBox ? NodeNames.name($0) : LoginMoves.shared.placeName($0)) } ?? login.from.map { "from " + $0 }
            ?? (login.duplicate ? AccountText.duplicate : login.signedOut ? AccountText.loginSignedOut : nil)
        let words = [main, state].compactMap { $0 }
        return (words.isEmpty ? nil : words.joined(separator: " · "), false, false)
    }
}

struct LoginPick {
    fileprivate init() {}
}

extension LoginPick {
    static func byHandOnLink() -> LoginPick { LoginPick() }

    static func byMove() -> LoginPick { LoginPick() }
}

struct LoginRow: View {
    let state: AccountState
    let login: AccountStore.Login
    let caption: String?
    var warn = false
    var point = false
    let plan: String?
    let reading: Bool
    let usage: LoginUsage.State
    let usageKey: LoginUsage.Key
    let now: Date
    let labelWidth: CGFloat
    let hovered: Bool
    let hover: (Bool) -> Void
    @Environment(TabStops.self) private var stops: TabStops?

    static let hoverRead: Duration = .milliseconds(300)

    var body: some View {
        let id = StoryID.Composer.accountLogin(AccountStore.loginKey(login.id))
        let title = login.email.map(AccountPrivacy.shared.shown) ?? (login.id == nil ? "Main account" : "Account")
        let menuOpen = state.palette == .login(login.id)
        let moving: Bool = if !state.store.onBox, case .moving = LoginMoves.shared.line(state.provider, login.id) { true } else { false }
        Button { if !login.active, login.onBox == nil, !moving { state.switchLogin(login.id, LoginPick()) } } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    Text(title)
                        .font(login.active ? TextStyle.title : TextStyle.body)
                        .foregroundStyle(login.active ? Theme.text : Theme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .tip(title)
                    Spacer(minLength: Space.md)
                    if let pill = LoginRow.pill(usage, plan: plan) { PlanPill(text: pill) }
                    ZStack {
                        if (hovered || menuOpen) && state.hasLoginMenu(login) {
                            LoginMenuButton(state: state, login: login.id)
                        } else if reading {
                            SpinningArc().frame(width: Size.spinner, height: Size.spinner)
                        } else if login.active {
                            Image(systemName: "checkmark").font(TextStyle.label).foregroundStyle(Theme.accent)
                        }
                    }
                    .frame(width: Size.MessageActions.button, height: Size.MessageActions.button)
                }
                if let caption {
                    HStack(spacing: Space.xs) {
                        if point { Circle().fill(Theme.warning).frame(width: 6, height: 6) }
                        Text(caption).font(TextStyle.caption).foregroundStyle(warn ? Theme.warning : Theme.tertiary).lineLimit(1).truncationMode(.tail)
                    }
                }
                if state.askingMove?.login == login.id, state.askingMove != nil { MoveQuestion(state: state, id: id) }
                LoginMeters(state: usage, signedOut: login.signedOut, now: now, labelWidth: labelWidth, onBox: login.onBox != nil)
                    .padding(.top, Space.xs)
            }
            .padding(.horizontal, Space.sm)
            .padding(.vertical, Space.xs)
            .frame(maxWidth: .infinity, minHeight: Size.Picker.method, alignment: .leading)
            .hoverFill(hovered && !login.active, Theme.Row.hover(.surface))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .onHover(perform: hover)
        .storyID(id)
        .storyAction(id.part(.hover)) { hover(true) }
        .task(id: !login.active && (hovered || stops?.current == id.raw)) {
            guard !login.active, hovered || stops?.current == id.raw else { return }
            try? await Task.sleep(for: Self.hoverRead)
            guard !Task.isCancelled else { return }
            state.store.loginUsage.hover(usageKey)
        }
        .tabStop(id) { if login.onBox == nil { state.switchLogin(login.id, LoginPick()) } }
        .accessibilityAddTraits(login.active ? .isSelected : [])
    }

    static func pill(_ usage: LoginUsage.State, plan: String?) -> String? {
        if case .ready(let reading, _) = usage {
            let perToken = if case .perToken = reading.account.access { true } else { false }
            if let pill = AccountPrivacy.pill(plan: reading.account.plan, perToken: perToken) { return pill }
        }
        return AccountPrivacy.pill(plan: plan, perToken: false)
    }
}

private struct PlanPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(TextStyle.caption)
            .fontWeight(.medium)
            .foregroundStyle(Theme.secondary)
            .lineLimit(1)
            .padding(.horizontal, Space.xs)
            .frame(height: Size.Account.pill)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Size.Account.pillRadius))
            .fixedSize()
    }
}

struct PrivacyButton: View {
    @StateObject private var hovered = Local(false)

    var body: some View {
        let privacy = AccountPrivacy.shared
        let id = StoryID.Composer.accountPrivacy
        let flip: @MainActor () -> Void = { privacy.on.toggle() }
        Button(action: flip) {
            HStack(spacing: Space.xs) {
                Image(systemName: privacy.on ? "eye.slash" : "eye").font(TextStyle.caption)
                if privacy.on { Text("Private").font(TextStyle.caption) }
            }
            .foregroundStyle(privacy.on ? Theme.accent : hovered.value ? Theme.text : Theme.secondary)
            .padding(.horizontal, Space.sm)
            .frame(height: Size.smallButton)
            .background(privacy.on ? Theme.Account.privateFill : hovered.value ? Theme.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(privacy.on ? "Show emails" : "Hide emails")
        .storyID(id)
        .tabStop(id, action: flip)
        .accessibilityLabel(Text("Private emails"))
        .accessibilityValue(Text(privacy.on ? "On" : "Off"))
    }
}


private struct LoginFallback: View {
    let state: AccountState
    let provider: String
    let serial: Int
    @StateObject private var input = Local("")
    @StateObject private var sending = Local(false)
    @StateObject private var reason = Local<String?>(nil)
    @FocusState private var focused: Bool
    private var store: AccountStore { state.store }
    private var callback: Bool { provider == "codex" }
    private var fieldID: StoryID { StoryID.Composer.accountField("login") }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                if state.editor == .login {
                    SecureField("", text: $input.value, prompt: Text(callback ? "Callback URL" : "Sign-in code").foregroundStyle(Theme.tertiary))
                        .focused($focused)
                        .fieldWell(focused: focused)
                        .storyID(fieldID)
                        .onSubmit(submit)
                        .onAppear { focused = true }
                    Button("Submit", action: submit)
                        .smallButton(prominent: true)
                        .disabled(sending.value || input.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .storyID(fieldID.part(.submit))
                } else {
                    Button(callback ? "Paste callback URL…" : "Enter sign-in code…") { state.enterSignInCode() }
                        .smallButton()
                        .storyID(fieldID.part(.open))
                        .tabStop(fieldID.part(.open)) { state.enterSignInCode() }
                }
                if store.methods(provider).contains(where: { $0.kind == .deviceCode }) {
                    Button("Use Device Code") { state.useDeviceCode() }
                        .smallButton()
                        .storyID(fieldID.part(.method))
                        .tabStop(fieldID.part(.method)) { state.useDeviceCode() }
                }
            }
            if state.editor == .login, let error = reason.value {
                Text(error).font(TextStyle.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { input.value = "" }
    }

    private func submit() {
        let sent = input.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending.value, !sent.isEmpty else { return }
        input.value = ""
        reason.value = nil
        sending.value = true
        Task {
            defer { sending.value = false }
            do {
                try await store.submitSignIn(sent, provider: provider, serial: serial)
            } catch let reason as LoginCallback.Failure {
                self.reason.value = reason.errorDescription
            } catch {
                // CLI and network errors can echo a credential; never show their text in this field.
                self.reason.value = "Couldn't finish signing in. Try again or start a new sign-in."
            }
        }
    }
}

private struct MoveQuestion: View {
    let state: AccountState
    let id: StoryID

    var body: some View {
        HStack(spacing: Space.sm) {
            Text("It's the only login here: chats here sign in again.").font(TextStyle.caption).foregroundStyle(Theme.secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.sm)
            Button("No") { state.cancelMove() }.buttonStyle(.plain).font(TextStyle.caption).foregroundStyle(Theme.secondary)
                .storyID(id.part(.deny), press: { state.cancelMove() })
            Button("Move") { state.confirmMove() }.buttonStyle(.plain).font(TextStyle.caption).foregroundStyle(Theme.accent)
                .storyID(id.part(.allow), press: { state.confirmMove() })
        }
        .padding(.top, Space.xs)
    }
}
