import AppKit
import HostClient
import SwiftUI

struct BoxAddFolderField: View {
    let alias: String
    let close: () -> Void
    let added: (BoxFolder) -> Void
    @StateObject private var path = Local("")
    @StateObject private var failed = Local<String?>(nil)
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            TextField("", text: Binding(get: { path.value }, set: { path.value = $0; failed.value = nil }), prompt: Text("~/Code/project").foregroundStyle(Theme.tertiary))
                .textFieldStyle(.plain)
                .font(Chrome.label)
                .focused($focused)
                .fieldWell(focused: focused)
                .onSubmit(submit)
                .onExitCommand(perform: close)
                .onAppear { focused = true }
            Text(failed.value ?? "A folder already on \(NodeNames.name(alias))")
                .font(Chrome.caption)
                .foregroundStyle(failed.value == nil ? Theme.tertiary : Theme.danger)
        }
        .padding(.vertical, Space.xs)
    }

    private func submit() {
        let typed = path.value.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return }
        Task {
            switch await BoxList.shared.addFolder(alias, path: typed) {
            case .success(let folder): added(folder)
            case .failure(let refusal): failed.value = refusal.message
            }
        }
    }
}

struct BoxFolderGlyphs: View {
    let place: BoxPlace
    let here: NSWindow?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: Space.xxs) {
            if let here {
                glyph("return", help: "Open here") {
                    openWindow(value: place)
                    here.close()
                }
            }
            glyph("macwindow.badge.plus", help: "Open in new window") { openWindow(value: place) }
        }
    }

    private func glyph(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        IconButton(symbol: symbol, kind: .mini, font: Chrome.caption, help: help, action: action)
    }
}

extension Workspace {
    var givesWay: NSWindow? { tabs.count == 1 && tabs[0].isEmpty ? window : nil }
}
