import AppKit
import HostClient
import Observation
import SwiftUI

package struct BoxAddChoices: Equatable, Sendable {
    package var found: [ClaimPeer]
    package var newBox: Bool
    package var ssh: Bool { true }

    package init(found: [ClaimPeer] = [], newBox: Bool = false) {
        self.found = found
        self.newBox = newBox
    }

    package static func make(net: DevicesPicture.Net, found: [ClaimPeer], release: Bool?) -> BoxAddChoices {
        BoxAddChoices(found: net == .running ? found : [], newBox: release == true)
    }

    package var sshOnly: Bool { found.isEmpty && !newBox }
}

@MainActor @Observable
package final class HostRelease {
    package static let shared = HostRelease()

    private(set) var hasScript: Bool?
    @ObservationIgnored package var fetch: @Sendable () async -> (status: Int, data: Data)?
    @ObservationIgnored private var asking: Task<Void, Never>?

    nonisolated package static let latest = URL(string: "https://api.github.com/repos/\(Updater.repo)/releases/latest")!
    nonisolated package static let script = "kore-host.sh"

    package init(fetch: (@Sendable () async -> (status: Int, data: Data)?)? = nil) {
        let story = StorylineSeams.backend != nil
        self.fetch = fetch ?? { story ? nil : await Self.ask() }
    }

    package func check() async {
        if hasScript != nil { return }
        if let asking { return await asking.value }
        let fetch = fetch
        let task = Task { @MainActor in
            guard let answer = await fetch() else { return }
            hasScript = Self.hasScript(status: answer.status, data: answer.data)
        }
        asking = task
        await task.value
        asking = nil
    }

    package func forget() { hasScript = nil }

    nonisolated static func hasScript(status: Int, data: Data) -> Bool? {
        switch status {
        case 200:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let assets = json["assets"] as? [[String: Any]] ?? []
            return assets.contains { $0["name"] as? String == script }
        case 404: return false
        default: return nil
        }
    }

    nonisolated private static func ask() async -> (status: Int, data: Data)? {
        var request = URLRequest(url: latest, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }
}

@MainActor
package protocol BoxAdding: AnyObject {
    func suggestions(_ typed: String) -> [String]
    func addBox(_ alias: String)
    func note(_ alias: String) -> BoxList.Note?
    func act(_ action: BoxFix, on alias: String) async
}

extension BoxList: BoxAdding {
    package func addBox(_ alias: String) {
        guard let alias = Self.alias(alias) else { return }
        add(alias)
        Task { await probe(alias) }
    }

    package func note(_ alias: String) -> Note? { box(alias)?.note }
}

struct BoxAddChoicesList: View {
    let net: DevicesPicture.Net
    let useSSH: @MainActor () -> Void
    let newBox: @MainActor () -> Void
    let ready: @MainActor (String) -> Void
    var asked: @MainActor () -> Void = {}
    @StateObject private var peers = Local<[ClaimPeer]>([])
    @StateObject private var refused = Local<[String: String]>([:])
    @StateObject private var looking = Local(false)

    var body: some View {
        let choices = BoxAddChoices.make(net: net, found: peers.value, release: HostRelease.shared.hasScript)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(choices.found) { peer in
                BoxAddRow(glyph: .box, title: peer.name, detail: refused.value[peer.id] ?? "on your tailnet", story: StoryID.Net.welcomePeer(peer.name)) {
                    claim(peer)
                }
            }
            if looking.value, choices.found.isEmpty {
                HStack(spacing: Space.md) {
                    NetSpinner().frame(width: Size.Net.mark, height: Size.Net.mark)
                    Text("Looking on your tailnet").font(Theme.Net.detail).foregroundStyle(Theme.tertiary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Space.xl)
                .frame(maxWidth: .infinity, minHeight: Size.Net.line, alignment: .leading)
            }
            if !choices.found.isEmpty || looking.value { Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.xs + 1) }
            BoxAddRow(glyph: nil, title: "Use SSH…", detail: nil, story: StoryID.Net.useSSH, action: useSSH)
            if choices.newBox {
                BoxAddRow(glyph: nil, title: "New box…", detail: nil, story: StoryID.Net.newBox, action: newBox)
            }
        }
        .transaction { $0.animation = nil }
        .task(id: net == .running) {
            async let release: Void = HostRelease.shared.check()
            if net == .running {
                if peers.value.isEmpty { looking.value = true }
                peers.value = (await Devices.shared.claims?.peers() ?? []).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
                looking.value = false
            }
            await release
        }
    }

    private func claim(_ peer: ClaimPeer) {
        Task { @MainActor in
            switch await WelcomeClaim.ask(peer, ready: ready) {
            case .some(let refusal): refused.value[peer.id] = refusal
            case nil: asked()
            }
        }
    }
}

struct BoxAddRow: View {
    let glyph: NetGlyph.Kind?
    let title: String
    let detail: String?
    let story: StoryID
    let action: @MainActor () -> Void
    @StateObject private var lit = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Group { if let glyph { NetGlyph(kind: glyph).foregroundStyle(Theme.Net.glyph) } else { Color.clear } }
                    .frame(width: Size.Net.mark, height: Size.Net.mark)
                Text(title).font(Theme.Net.name).foregroundStyle(Theme.text).lineLimit(1)
                if let detail { Text(detail).font(Theme.Net.detail).foregroundStyle(Theme.tertiary).lineLimit(1) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.xxs + 1)
            .frame(maxWidth: .infinity, minHeight: Size.Net.line, alignment: .leading)
            .background(lit.value ? Theme.Net.rowLit : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { lit.value = $0 }
        .storyID(story, press: action)
    }
}

struct BoxAliasEntry: View {
    @Binding var text: String
    let story: StoryID
    let suggestions: [String]
    let add: (String) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BoxAliasField(text: $text, add: add, cancel: cancel)
                .storyID(story)
            ForEach(suggestions.prefix(5), id: \.self) { host in
                Button { add(host) } label: {
                    Text(host).font(Chrome.label).foregroundStyle(Theme.secondary).lineLimit(1)
                        .padding(.horizontal, Space.sm)
                        .frame(maxWidth: .infinity, minHeight: Layout.Options.row, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .storyID(StoryID.Net.boxHost(host), press: { add(host) })
            }
        }
    }
}

struct NewBoxBody: View {
    let ready: @MainActor (String) -> Void
    let asked: @MainActor () -> Void
    @StateObject private var copied = Local(false)
    @StateObject private var refusal = Local<String?>(nil)

    var body: some View {
        let on = Devices.shared.picture().net == .running
        VStack(alignment: .leading, spacing: 0) {
            Text("Run this on the box:").font(Theme.Net.line).foregroundStyle(Theme.tertiary)
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.xs)
            HStack(spacing: Space.md) {
                Text(Devices.installLine).font(Theme.Net.monoSmall).foregroundStyle(Theme.Net.monoText).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Button(action: copy) {
                    HStack(spacing: Space.sm) {
                        NetGlyph(kind: .copy, size: Size.Net.smallGlyph)
                        Text(copied.value ? "Copied" : "Copy")
                    }
                }
                .buttonStyle(NetButtonStyle(height: Size.Net.smallButton))
                .storyID(StoryID.Net.copyInstall, press: copy)
            }
            .padding(.leading, Space.md + 1)
            .padding(.trailing, Space.sm)
            .padding(.vertical, Space.sm)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.xxs)
            .padding(.bottom, Space.sm)
            HStack(spacing: Space.sm) {
                if !on {
                    Text("KoreNet is off")
                    Text("·")
                    Button("Turn on") { Devices.shared.setOn(true) }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                        .storyID(StoryID.Net.newBoxTurnOn, press: { Devices.shared.setOn(true) })
                } else if let refusal = refusal.value {
                    Text(refusal)
                } else {
                    NetSpinner()
                    Text("Waiting for the box")
                }
            }
            .font(Theme.Net.line)
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.xs + 1)
        }
        .task(id: on) {
            guard on else { return }
            Devices.shared.openAddWindow()
            guard let claims = Devices.shared.claims, let peer = await claims.newBox() else { return }
            if let why = await WelcomeClaim.ask(peer, ready: ready) { refusal.value = why } else { asked() }
        }
        .onDisappear { Devices.shared.claims?.cancel() }
    }

    private func copy() {
        StoryHost.pasteboard.clearContents()
        StoryHost.pasteboard.setString(Devices.installLine, forType: .string)
        copied.value = true
        Task { @MainActor in
            try? await Task.sleep(for: Size.Net.copiedFor)
            copied.value = false
        }
    }
}
