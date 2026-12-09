package dev.kore.phone.ui

import kotlinx.serialization.json.JsonObject

object Offers {
    fun caps(welcome: JsonObject?): Set<String> = welcome?.strs("caps").orEmpty().toSet()

    fun caps(welcome: JsonObject?, last: Set<String>?): Set<String> = if (welcome != null) caps(welcome) else last.orEmpty()

    fun groups(caps: Set<String>, laid: Boolean = false): Boolean = laid || "group" in caps || unsaid(caps)
    fun boards(caps: Set<String>, laid: Boolean = false): Boolean = laid || "board" in caps || unsaid(caps)

    fun laid(caps: Set<String>, snapshot: JsonObject?): Boolean =
        LAYOUT in caps && (snapshot?.get("layout") as? JsonObject)?.str("mode") == "active"

    const val LAYOUT = "layout-authority"
    fun uploads(caps: Set<String>): Boolean = "blob" in caps || "upload" in caps

    private fun unsaid(caps: Set<String>): Boolean = caps.isNotEmpty() && "box" !in caps && "group" !in caps && "board" !in caps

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

    fun boardItems(caps: Set<String>, laid: Boolean = false): List<String> = listOfNotNull("Close board".takeIf { boards(caps, laid) })

    fun newItems(caps: Set<String>, canReopen: Boolean, laid: Boolean = false): List<String> = listOfNotNull(
        "Board".takeIf { boards(caps, laid) },
        "Reopen closed tab".takeIf { canReopen },
    )

    fun uploadsOff(caps: Set<String>, control: Boolean, box: Boolean, name: String, welcomed: Boolean = true): String? = when {
        !welcomed -> "Not connected to $name."
        uploads(caps) -> null
        !control -> "This phone can only watch $name."
        box -> "Files need a newer kore-host on $name."
        else -> "Files need a newer Kore on $name."
    }
}
