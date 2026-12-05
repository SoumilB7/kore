import AppKit
import SwiftUI
import src

/// The notebook bar under the path row (design §1a): Run All, Restart, Interrupt (live only
/// while something runs), Clear All Outputs, then Variables and Outline, and the kernel picker
/// at the right. A narrow window drops the labels and keeps the tips (design §5a).
struct NotebookBar: View {
    let editor: NotebookEditor
    let narrow: Bool

    var body: some View {
        let running = editor.runner.isRunning
        HStack(spacing: Space.xxs) {
            button("Run All", "forward.fill", key: "runall") { editor.runAll() }
            button("Restart", "arrow.clockwise", key: "restart", enabled: editor.runner.kernel != nil) { editor.restart() }
            button("Interrupt", "stop.fill", key: "interrupt", enabled: running) { editor.interrupt() }
            button("Clear All Outputs", "text.badge.xmark", key: "clear") { editor.clearAllOutputs() }
            Rectangle().fill(Theme.border)
                .frame(width: Size.Notebook.barRule.width, height: Size.Notebook.barRule.height)
                .padding(.horizontal, Space.xs)
            button("Variables", "curlybraces", key: "variables", on: editor.variablesOpen) { editor.variablesOpen.toggle() }
            button("Outline", "list.bullet.indent", key: "outline", on: editor.outlineOpen) { editor.outlineOpen.toggle() }
            Spacer(minLength: Space.md)
            NotebookKernelChip(editor: editor, narrow: narrow)
        }
        .padding(.horizontal, Space.md)
        .frame(height: Size.Notebook.bar)
        .overlay(alignment: .bottom) { Rule() }
    }

    private func button(_ title: String, _ symbol: String, key: String, enabled: Bool = true, on: Bool = false, action: @escaping () -> Void) -> some View {
        NotebookBarButton(title: title, symbol: symbol, label: !narrow, enabled: enabled, on: on, action: action)
            .storyID(StoryID.Notebook.bar(key), press: { if enabled { action() } })
    }
}

private struct NotebookBarButton: View {
    let title: String
    let symbol: String
    let label: Bool
    let enabled: Bool
    let on: Bool
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        let lit = enabled && (hovered.value || on)
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Image(systemName: symbol)
                if label { Text(title).lineLimit(1) }
            }
            .font(TextStyle.Notebook.bar)
            .foregroundStyle(lit ? Theme.text : Theme.secondary)
            .padding(.horizontal, label ? Size.Notebook.barButtonPadding : Space.sm)
            .frame(height: Size.Notebook.barButton)
            .background(lit ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .opacity(enabled ? 1 : Theme.off)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovered.value = $0 }
        .tip(title)
    }
}

// MARK: - The kernel picker

/// The kernel's chip (design §1c): a hollow ring idle, a filled dot busy, red and crossed out
/// when disconnected; "Starting python3…" with a spinner while it starts.
private struct NotebookKernelChip: View {
    let editor: NotebookEditor
    let narrow: Bool
    @StateObject private var hovered = Local(false)

    var body: some View {
        let label = editor.kernelLabel
        let state = editor.runner.kernelState
        let dead: Bool = { if case .dead? = state { true } else if case .disconnected? = state { true } else { false } }()
        Button { toggle() } label: {
            HStack(spacing: Space.sm) {
                if editor.startingSpec != nil || state == .starting || state == .restarting {
                    NotebookSpinner().scaleEffect(Size.Notebook.kernelDot / Size.Notebook.spinner)
                        .frame(width: Size.Notebook.kernelDot, height: Size.Notebook.kernelDot)
                } else {
                    NotebookKernelDot(state: state)
                }
                Text(narrow ? label.name.replacingOccurrences(of: "…", with: "") : label.name)
                    .foregroundStyle(dead ? Theme.Notebook.kernelDead : Theme.text)
                if !narrow, let detail = label.detail {
                    Text("· " + detail).foregroundStyle(dead ? Theme.Notebook.kernelDead : Theme.secondary)
                }
                Image(systemName: "chevron.down").font(TextStyle.Notebook.status).foregroundStyle(Theme.tertiary)
            }
            .font(TextStyle.Notebook.bar)
            .lineLimit(1)
            .padding(.horizontal, Size.Notebook.kernelPadding)
            .frame(height: Size.Notebook.barButton)
            .background(hovered.value ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(tip)
        .storyID(StoryID.Notebook.kernel, press: toggle)
    }

    private func toggle() {
        if !editor.pickerOpen, editor.refusedRestricted(then: { [editor] in
            editor.pickerOpen = true
            editor.pickerPage = .kernels
            Task { await editor.loadKernels() }
        }) { return }
        editor.pickerOpen.toggle()
        if editor.pickerOpen {
            editor.pickerPage = .kernels
            Task { await editor.loadKernels() }
        }
    }

    /// "python3 · Python 3.12 · ~/.venvs/kore · idle".
    private var tip: String {
        let spec = editor.runner.kernel?.spec ?? editor.preferredSpec
        guard let spec else { return "Select a kernel" }
        var parts = [spec.name, NotebookEditor.version(spec)]
        if let path = spec.interpreter { parts.append((path as NSString).abbreviatingWithTildeInPath) }
        switch editor.runner.kernelState {
        case .busy?: parts.append("busy")
        case .idle?: parts.append("idle")
        case .starting?, .restarting?: parts.append("starting")
        case .dead?, .disconnected?: parts.append("disconnected")
        case nil: parts.append("not started")
        }
        return parts.joined(separator: " · ")
    }
}

struct NotebookKernelDot: View {
    let state: KernelState?

    var body: some View {
        let size = Size.Notebook.kernelDot
        switch state {
        case .busy?:
            Circle().fill(Theme.Notebook.kernelBusy).frame(width: size, height: size)
        case .dead?, .disconnected?:
            ZStack {
                Circle().strokeBorder(Theme.Notebook.kernelDead, lineWidth: Size.Notebook.kernelDotLine)
                Rectangle().fill(Theme.Notebook.kernelDead).frame(width: size + Space.xs, height: Size.Notebook.kernelDotLine)
                    .rotationEffect(.degrees(-45))
            }
            .frame(width: size, height: size)
        default:
            Circle().strokeBorder(Theme.Notebook.kernelIdle, lineWidth: Size.Notebook.kernelDotLine).frame(width: size, height: size)
        }
    }
}

/// The kernel picker (design §3a, §3b): a Kore popup with accent corners under the chip.
/// Jupyter's kernel specs, the kernels already running on Kore's server, then "Select another
/// kernel…"; without Jupyter, one line and "Install Jupyter", which asks first.
struct NotebookKernelPicker: View {
    let editor: NotebookEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch editor.availability {
            case nil:
                Text("Looking for Jupyter…").font(TextStyle.label).foregroundStyle(Theme.tertiary).padding(Space.md)
            case .noPython?:
                Text("Kore can't find Python 3 on this Mac.").font(TextStyle.body).foregroundStyle(Theme.text).padding(Space.md)
            case .missing(_, let version, let command)?:
                Text("Jupyter isn't installed for Python \(version).").font(TextStyle.body).foregroundStyle(Theme.text)
                    .padding(.horizontal, Space.md).padding(.top, Space.md)
                HStack {
                    Spacer()
                    Button("Install Jupyter") { install(command) }
                        .buttonStyle(SubtleButtonStyle())
                        .storyID(StoryID.Notebook.install, press: { install(command) })
                }
                .padding(Space.md)
            case .ready? where editor.pickerPage == .another:
                another
            case .ready? where editor.pickerPage == .server:
                NotebookServerForm(editor: editor)
            case .ready?:
                header(editor.serverLabel.map { "Kernels on \($0)" } ?? "Jupyter kernels")
                ForEach(editor.specs) { spec in
                    let current = (editor.runner.kernel?.spec ?? editor.preferredSpec)?.name == spec.name
                    NotebookPickerRow(title: "\(spec.name) · \(NotebookEditor.version(spec))", detail: spec.interpreter.map { ($0 as NSString).abbreviatingWithTildeInPath }, checked: current) {
                        editor.choose(spec)
                    }
                    .storyID(StoryID.Notebook.pickerSpec(spec.name), press: { editor.choose(spec) })
                }
                let others = editor.running.filter { $0.id != editor.runner.kernel?.id }
                if !others.isEmpty {
                    header("Running")
                    ForEach(others) { kernel in
                        NotebookPickerRow(title: "\(kernel.specName) · \(kernel.notebookPath.map { ($0 as NSString).lastPathComponent } ?? "no notebook")", detail: Self.idle(kernel), checked: false) {
                            editor.join(kernel)
                        }
                        .storyID(StoryID.Notebook.pickerRunning(kernel.id), press: { editor.join(kernel) })
                    }
                }
                Rule().padding(.vertical, Space.xs).padding(.horizontal, Space.sm)
                if editor.serverLabel != nil {
                    NotebookPickerRow(title: "Kore's own Jupyter", detail: nil, checked: false) { editor.useKoreServer() }
                        .storyID(StoryID.Notebook.pickerKore, press: editor.useKoreServer)
                }
                NotebookPickerRow(title: "Select another kernel…", detail: nil, checked: false) { editor.showAnother() }
                    .storyID(StoryID.Notebook.pickerOther, press: editor.showAnother)
            }
        }
        .padding(Space.sm)
        .frame(width: Size.Notebook.pickerWidth, alignment: .leading)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .storyID(StoryID.Notebook.picker)
    }

    private func header(_ title: String) -> some View {
        Text(title).font(TextStyle.Notebook.status).foregroundStyle(Theme.tertiary)
            .padding(.horizontal, Space.md).padding(.top, Space.sm).padding(.bottom, Space.xxs)
    }

    /// "idle for 4 min", "busy".
    static func idle(_ kernel: RunningKernelInfo) -> String {
        switch kernel.state {
        case .busy: return "busy"
        case .idle:
            guard let last = kernel.lastActivity else { return "idle" }
            let minutes = Int(Date().timeIntervalSince(last) / 60)
            return minutes < 1 ? "idle" : "idle for \(minutes) min"
        default: return "starting"
        }
    }

    /// "Install Jupyter" asks first, naming the exact command (design §3b).
    private func install(_ command: String) {
        editor.pickerOpen = false
        Task { await editor.install(command) }
    }

    /// "Select another kernel…" (design §3a): Python environments with ipykernel near the
    /// notebook, servers Kore knows, and an existing server's address.
    @ViewBuilder private var another: some View {
        header("Python environments")
        if editor.otherSpecs.isEmpty {
            Text("None found near this notebook.").font(TextStyle.caption).foregroundStyle(Theme.tertiary)
                .padding(.horizontal, Space.md).padding(.vertical, Space.xs)
        }
        ForEach(editor.otherSpecs) { spec in
            NotebookPickerRow(title: spec.displayName, detail: spec.interpreter.map { ($0 as NSString).abbreviatingWithTildeInPath }, checked: false) {
                editor.choose(spec)
            }
            .storyID(StoryID.Notebook.pickerSpec(spec.name), press: { editor.choose(spec) })
        }
        if !editor.knownServers.isEmpty {
            header("Jupyter servers")
            ForEach(editor.knownServers, id: \.self) { server in
                NotebookPickerRow(title: NotebookEditor.address(server), detail: nil, checked: false) {
                    Task { await editor.connect(server.absoluteString, token: nil, remember: false) }
                }
                .storyID(StoryID.Notebook.pickerServer(NotebookEditor.address(server)), press: {
                    Task { await editor.connect(server.absoluteString, token: nil, remember: false) }
                })
            }
        }
        Rule().padding(.vertical, Space.xs).padding(.horizontal, Space.sm)
        NotebookPickerRow(title: "Existing Jupyter server…", detail: nil, checked: false) { editor.pickerPage = .server }
            .storyID(StoryID.Notebook.pickerExisting, press: { editor.pickerPage = .server })
    }
}

private struct NotebookPickerRow: View {
    let title: String
    let detail: String?
    let checked: Bool
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Image(systemName: "checkmark").font(TextStyle.Notebook.status).foregroundStyle(Theme.accent).opacity(checked ? 1 : 0)
                    .frame(width: Space.xxl)
                VStack(alignment: .leading, spacing: Space.xxs / 2) {
                    Text(title).font(TextStyle.body).foregroundStyle(Theme.text).lineLimit(1)
                    if let detail { Text(detail).font(TextStyle.caption).foregroundStyle(Theme.tertiary).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
            .frame(minHeight: Size.Notebook.pickerRow)
            .background(hovered.value ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
    }
}

/// An existing Jupyter server (design §3a): its address (or the whole link Jupyter prints), a
/// token if the link has none, and whether Kore keeps the token.
private struct NotebookServerForm: View {
    let editor: NotebookEditor
    @StateObject private var address = Local("")
    @StateObject private var token = Local("")
    @StateObject private var remember = Local(false)
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Existing Jupyter server").font(TextStyle.Notebook.status).foregroundStyle(Theme.tertiary)
            field("http://localhost:8888/lab?token=…", text: address, id: StoryID.Notebook.serverAddress)
                .focused($focused)
            field("Token, if the link has none", text: token, id: StoryID.Notebook.serverToken, secure: true)
            Toggle("Remember this server", isOn: Binding(get: { remember.value }, set: { remember.value = $0 }))
                .toggleStyle(.checkbox)
                .font(TextStyle.label)
                .storyID(StoryID.Notebook.serverRemember, press: { remember.value.toggle() })
            if let error = editor.connectError {
                Text(error).font(TextStyle.caption).foregroundStyle(Theme.danger).lineLimit(2)
            }
            HStack {
                Button("Back") { editor.pickerPage = .another }.buttonStyle(SubtleButtonStyle())
                Spacer()
                Button(editor.connecting ? "Connecting…" : "Connect", action: connect)
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(address.value.trimmingCharacters(in: .whitespaces).isEmpty || editor.connecting)
                    .storyID(StoryID.Notebook.serverConnect, press: connect)
            }
        }
        .padding(Space.md)
        .onAppear { focused = true }
    }

    private func field(_ prompt: String, text: Local<String>, id: StoryID, secure: Bool = false) -> some View {
        Group {
            if secure {
                SecureField("", text: Binding(get: { text.value }, set: { text.value = $0 }), prompt: Text(prompt).foregroundStyle(Theme.tertiary))
            } else {
                TextField("", text: Binding(get: { text.value }, set: { text.value = $0 }), prompt: Text(prompt).foregroundStyle(Theme.tertiary))
                    .onSubmit(connect)
            }
        }
        .textFieldStyle(.plain)
        .font(TextStyle.label)
        .padding(.horizontal, Space.md)
        .frame(height: Size.Notebook.inputField)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
        .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
        .storyID(id)
    }

    private func connect() {
        let (a, t, r) = (address.value, token.value, remember.value)
        Task { await editor.connect(a, token: t, remember: r) }
    }
}

// MARK: - The notice

/// A restricted folder's notebook (`NotebookEditor.restricted`), once Run, Run All or the kernel
/// picker was asked for: one line in the notice bar's place; "Trust to run" is the window's
/// trust card.
struct NotebookRestrictedLine: View {
    let editor: NotebookEditor
    @StateObject private var hovered = Local(false)

    var body: some View {
        HStack(spacing: Space.xs) {
            Text("This folder is restricted").foregroundStyle(Theme.secondary)
            Text("·").foregroundStyle(Theme.tertiary)
            Button { editor.trustToRun() } label: {
                Text("Trust to run").foregroundStyle(hovered.value ? Theme.text : Theme.accent)
            }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .storyID(StoryID.Notebook.trustToRun, press: { editor.trustToRun() })
            Spacer(minLength: Space.md)
        }
        .font(TextStyle.label)
        .lineLimit(1)
        .padding(.horizontal, Space.xl)
        .frame(height: Size.Notebook.notice)
        .overlay(alignment: .bottom) { Rule() }
        .storyID(StoryID.Notebook.restricted)
    }
}

/// The kernel died or couldn't start (design §4d): the renderer's notice bar, a red point, one
/// line and Restart.
struct NotebookNotice: View {
    let message: String
    let editor: NotebookEditor

    var body: some View {
        HStack(spacing: Space.md) {
            Circle().fill(Theme.Notebook.noticePoint).frame(width: Size.Notebook.noticePoint, height: Size.Notebook.noticePoint)
            Text(message).font(TextStyle.label).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: Space.md)
            Button("Restart") { restart() }
                .buttonStyle(SubtleButtonStyle())
                .storyID(StoryID.Notebook.noticeRestart, press: restart)
        }
        .padding(.horizontal, Space.xl)
        .frame(height: Size.Notebook.notice)
        .overlay(alignment: .bottom) { Rule() }
        .storyID(StoryID.Notebook.notice)
    }

    private func restart() {
        Task { await editor.restartAfterDeath() }
    }
}
