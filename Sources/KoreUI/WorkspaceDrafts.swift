import Foundation
import src

extension Workspace {
    func watchDraft(_ chat: Chat) {
        chat.onDraftChanged = { [weak self, weak chat] in
            guard let self, let chat else { return }
            if LinkTaps.on { LinkTaps.draft?(chat) }
            if let services = chat.services as? BoxChatServices { return services.draftChanged(chat) }
            rememberDraft(chat)
            save()
        }
    }

    func watchTiles(_ tab: ChatTab) {
        for chat in tab.board?.chats.values ?? [:].values where chat.onDraftChanged == nil { watchDraft(chat) }
    }
}
