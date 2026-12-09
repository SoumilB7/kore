import Foundation
import HostClient
import LinkProtocol
import src

extension Chat {
    /// F30: a box chat this Mac doesn't follow (its tab not shown since Kore opened) takes what
    /// the box says needs the user in it: a card waiting, or a turn end not yet seen. Nil for
    /// every other chat: its own state shows.
    package var boxAttention: BoxAttention.Mark? {
        guard let (connection, id) = unfollowedBox else { return nil }
        return connection.attention.mark(id)
    }

    /// Its cards waiting on the box, as this Mac's chat's, for the phones this Mac serves.
    package var boxCards: [AttnItem] {
        guard let (connection, id) = unfollowedBox else { return [] }
        let mine = self.id.uuidString
        let via = boxVia
        return connection.attention.items(id).map {
            AttnItem(chatId: mine, provider: $0.provider, window: $0.window, chatTitle: $0.chatTitle, kind: $0.kind, cardId: $0.cardId, via: via)
        }
    }

    /// A box chat (followed here or not): the box's device id and its chat there, carried on what
    /// this Mac passes to its phones, so a phone linked to that box too alerts once.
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
