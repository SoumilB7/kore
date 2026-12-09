import Foundation
import HostClient
import LinkProtocol
import src

extension Chat {
    package var boxAttention: BoxAttention.Mark? {
        guard let (connection, id) = unfollowedBox else { return nil }
        return connection.attention.mark(id)
    }

    package var boxCards: [AttnItem] {
        guard let (connection, id) = unfollowedBox else { return [] }
        let mine = self.id.uuidString
        let via = boxVia
        return connection.attention.items(id).map {
            AttnItem(chatId: mine, provider: $0.provider, window: $0.window, chatTitle: $0.chatTitle, kind: $0.kind, cardId: $0.cardId, via: via)
        }
    }

    package var boxVia: AttnVia? {
        guard let box = services as? BoxChatServices, !box.mirror, let id = box.chatId,
              let device = box.connection.boxDevice else { return nil }
        return AttnVia(node: device.uuidString.lowercased(), chatId: id)
    }

    private var unfollowedBox: (HostConnection, String)? {
        guard let box = services as? BoxChatServices, !box.mirror, let id = box.chatId, !box.connection.isFollowed(id) else { return nil }
        return (box.connection, id)
    }
}
