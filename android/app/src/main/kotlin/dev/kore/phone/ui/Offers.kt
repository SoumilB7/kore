package dev.kore.phone.ui

import kotlinx.serialization.json.JsonObject

/**
 * What a device says it does in its welcome (`caps`), for the menus that offer it: tab groups and
 * boards are a Mac's ("group", "board"); a box ("box") offers them once it lays out its own windows
 * ([laid]: `layout-authority`, its layout `active`; S6, D4 C), its tabs' order too; before that its
 * windows offer only tabs. Files go where "blob" is said.
 */
object Offers {
    fun caps(welcome: JsonObject?): Set<String> = welcome?.strs("caps").orEmpty().toSet()

    /**
     * The caps the menus go by: the welcome's; before one (a cold start with no link yet), the
     * [last] this device said, so Group and Board don't vanish while it connects.
     */
    fun caps(welcome: JsonObject?, last: Set<String>?): Set<String> = if (welcome != null) caps(welcome) else last.orEmpty()

    fun groups(caps: Set<String>, laid: Boolean = false): Boolean = laid || "group" in caps || unsaid(caps)
    fun boards(caps: Set<String>, laid: Boolean = false): Boolean = laid || "board" in caps || unsaid(caps)

    /** A box that lays out its own windows: it says so in its welcome, and its layout is active. */
    fun laid(caps: Set<String>, snapshot: JsonObject?): Boolean =
        LAYOUT in caps && (snapshot?.get("layout") as? JsonObject)?.str("mode") == "active"

    const val LAYOUT = "layout-authority"
    fun uploads(caps: Set<String>): Boolean = "blob" in caps || "upload" in caps

    /** A Mac from before 0.3.5 did groups and boards without saying so; every box says "box". */
    private fun unsaid(caps: Set<String>): Boolean = caps.isNotEmpty() && "box" !in caps && "group" !in caps && "board" !in caps

    /**
     * A tab's long-press items, by label, in order. A box laying out its windows moves a tab
     * ([up], [down]: there's a tab before or after it).
     */
    fun tabItems(
        caps: Set<String>, box: Boolean, hasBoards: Boolean, closable: Boolean, laid: Boolean = false, up: Boolean = false, down: Boolean = false,
    ): List<String> = listOfNotNull(
        "Rename…",
        "Show on the Mac".takeIf { !box },
        "Move up".takeIf { laid && up },
        "Move down".takeIf { laid && down },
        "Group".takeIf { groups(caps, laid) },
        "Attach to board".takeIf { boards(caps, laid) && hasBoards },
        "Close tab".takeIf { closable },
    )

    /** A board's title's long-press items: closing it (`board.close`), its chats back to tabs. */
    fun boardItems(caps: Set<String>, laid: Boolean = false): List<String> = listOfNotNull("Close board".takeIf { boards(caps, laid) })

    /** ＋'s rows past the chats, by label. */
    fun newItems(caps: Set<String>, canReopen: Boolean, laid: Boolean = false): List<String> = listOfNotNull(
        "Board".takeIf { boards(caps, laid) },
        "Reopen closed tab".takeIf { canReopen },
    )

    /** Why 📎 doesn't open here, in one line; null when files can go. Before a welcome: not connected, whatever was last said. */
    fun uploadsOff(caps: Set<String>, control: Boolean, box: Boolean, name: String, welcomed: Boolean = true): String? = when {
        !welcomed -> "Not connected to $name."
        uploads(caps) -> null
        !control -> "This phone can only watch $name."
        box -> "Files need a newer kore-host on $name."
        else -> "Files need a newer Kore on $name."
    }
}
