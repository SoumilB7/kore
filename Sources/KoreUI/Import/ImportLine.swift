import AppKit
import KoreCore
import SwiftUI
import UniformTypeIdentifiers

struct ImportLine: View {
    let state: ImportState
    let open: @MainActor @Sendable () -> Void
    var locked: String? = nil
    @StateObject private var hovered = Local(false)

    var body: some View {
        let target = state.dropTarget
        Button(action: open) {
            HStack(spacing: Space.sm) {
                Image(systemName: "tray.and.arrow.down")
                Text(target ? "Drop to import" : "Import a chat")
            }
            .font(Chrome.label)
            .foregroundStyle(target ? Theme.accent : hovered.value ? Theme.text : Theme.tertiary)
            .padding(.horizontal, Space.sm)
            .frame(height: Size.importLine)
            .background(
                target ? Theme.commandFill : hovered.value ? Theme.toolHover : .clear, in: RoundedRectangle(cornerRadius: Radius.chip)
            )
            .overlay {
                if target { RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.accentLine, lineWidth: Stroke.hairline) }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.chip))
        }
        .buttonStyle(.plain)
        .disabled(locked != nil)
        .opacity(locked == nil ? 1 : Theme.missingLogo)
        .tip(locked ?? "")
        .onHover { hovered.value = $0 }
        .storyID(StoryID.Composer.importLine, press: open)
        .opacity(state.isOpen ? 0 : 1)
        .allowsHitTesting(!state.isOpen)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ImportDrop: DropDelegate {
    let state: ImportState
    let offered: Bool
    let dropped: (URL) -> Void

    func validateDrop(info: DropInfo) -> Bool { offered && Self.draggedChat() != nil }

    func dropEntered(info: DropInfo) { state.dropTarget = validateDrop(info: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: validateDrop(info: info) ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) { state.dropTarget = false }

    func performDrop(info: DropInfo) -> Bool {
        state.dropTarget = false
        guard offered, let file = Self.draggedChat() else { return false }
        dropped(file)
        return true
    }

    static func draggedChat() -> URL? {
        let urls = NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let urls, urls.count == 1, HandoffFormats.identify(urls[0], quick: true) != nil else { return nil }
        return urls[0]
    }
}

@MainActor
enum ImportFilePanel {
    static func choose(for provider: Provider, in window: NSWindow?, picked: @escaping (URL) -> Void) {
        if StoryHost.installed {
            if let url = StorylineSeams.chooseFile?() { picked(url) }
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        let filter = ChatFileFilter()
        panel.delegate = filter
        let store = HandoffFormats.all.first { $0.id != provider.id }?.store
        if let store, FileManager.default.fileExists(atPath: store.path) { panel.directoryURL = store }
        let done: (NSApplication.ModalResponse) -> Void = { response in
            withExtendedLifetime(filter) {
                if response == .OK, let url = panel.url { picked(url) }
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}

private final class ChatFileFilter: NSObject, NSOpenSavePanelDelegate {
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return true }
        return HandoffFormats.identify(url, quick: true) != nil
    }
}
