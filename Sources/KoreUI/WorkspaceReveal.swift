import src

extension Workspace {
    func shown(_ sessionId: String, provider: String? = nil) -> (tab: ChatTab, chat: Chat)? {
        for tab in tabs where tab.agent == nil {
            for chat in tab.board?.orderedChats ?? tab.chat.map({ [$0] }) ?? []
            where (provider == nil || chat.provider.id == provider) && (chat.listedId == sessionId || chat.fork?.id == sessionId) {
                return (tab, chat)
            }
        }
        return nil
    }

    func reveal(_ chat: Chat) {
        if let tab = tab(showing: chat) { show((tab, chat)) }
    }

    func show(_ found: (tab: ChatTab, chat: Chat)) {
        select(found.tab)
        if let board = found.tab.board, let tile = board.tile(of: found.chat) { board.focus(tile) }
    }
}
