import Foundation

/// What makes a chat a helper, said once for every rule about helpers (the Verifier via Kore-main,
/// 2026-12-03: the ground rule, the file guard and the box had each said it their own way).
///
/// One record: `ArsenalOpener`, the chat whose agent opened it (`by`) and that chat's turn it was
/// opened in (`turn`). The chat keeps it (`Chat.opener`; its tab keeps it on the Mac, a box chat's
/// `ChatRecord.opener` on kore-host, and the box hears of a Mac's through `setOpener`); none once
/// the owner takes it over (types in it, or moves it into a group of theirs: `Chat.takeOver`).
///
/// Each rule asks it here:
/// - any opener (`isHelper`): its deletes and overwrites ask the owner first (`HelperFileGuard`);
/// - this caller as its opener (`isHelper(of:)`): the helper's ground rule in front of what the
///   caller sends it (`HelperRule`); its archive and window close, and where its next
///   tab opens; a rollback of the turns it was opened in takes it back (`opened(by:in:)`).
///
/// A caller names itself by its opener key: `Workspace.openerKey` on the Mac, its box chat id on
/// kore-host (the same key a box chat has on the Mac). How many chats a caller may have open is a
/// budget of the chats it made, taken over or not, and no part of this.
package enum ArsenalHelpers {
    /// A helper of any chat's, not taken over.
    package static func isHelper(_ opener: ArsenalOpener?) -> Bool { opener != nil }

    /// A helper the chat keyed `key` opened, not taken over.
    /// Its opener's key then and `key` now name one chat across a session change (`ArsenalKeys`).
    package static func isHelper(_ opener: ArsenalOpener?, of key: String) -> Bool {
        guard let by = opener?.by else { return false }
        return ArsenalKeys.same(by, key)
    }

    /// A helper `key`'s chat opened in one of `turns` (a rollback's cut).
    package static func opened(_ opener: ArsenalOpener?, by key: String, in turns: Set<String>) -> Bool {
        guard isHelper(opener, of: key), let turn = opener?.turn else { return false }
        return turns.contains(turn)
    }
}

extension Chat {
    /// A helper (`ArsenalHelpers`): its deletes ask the owner first.
    package var isHelper: Bool { ArsenalHelpers.isHelper(opener) }

    /// A helper of the chat keyed `key` (`Workspace.openerKey`; a box chat id on kore-host).
    package func isHelper(of key: String) -> Bool { ArsenalHelpers.isHelper(opener, of: key) }

    /// The owner took it over: no chat's helper now, its deletes its own again.
    package func takeOver() { opener = nil }
}
