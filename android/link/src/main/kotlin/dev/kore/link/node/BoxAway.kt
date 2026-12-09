package dev.kore.link.node

/**
 * D7: what a command does while its box is out of reach. A message waits for the box a day and
 * shows as queued; a change to its windows' layout, or one that closes, removes or rolls back,
 * is refused at once, saying why, so nothing lands on a layout or a chat that moved meanwhile.
 * Anything else waits as every command does ([Outbox.TTL_MS]). A Mac's commands aren't touched.
 */
object BoxAway {
    enum class Way { WAIT, QUEUE, REFUSE }

    /** A message waits this long for its box, then says `expired`. */
    const val QUEUE_MS = 24 * 60 * 60 * 1000L

    /** What a box's window layout is, and what can't be undone: refused while it's away. */
    val refused = setOf(
        "tab.move", "tab.reopen", "group.set", "group.edit", "group.ungroup", "group.close",
        "board.new", "board.attach", "board.detach", "board.section", "board.close",
        "window.open", "window.reopen", "window.close", "chat.close", "chat.rollback", "chat.reminder",
        "history.archive", "history.rename",
    )

    const val CODE = "away"

    fun way(type: String?, box: Boolean): Way = when {
        !box -> Way.WAIT
        type == "chat.send" -> Way.QUEUE
        type in refused -> Way.REFUSE
        else -> Way.WAIT
    }

    /** The refusal's words, with the box's name. */
    fun line(name: String): String = "$name is out of reach: that waits until it's back."
}
