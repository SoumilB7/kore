package dev.kore.link.node

object BoxAway {
    enum class Way { WAIT, QUEUE, REFUSE }

    const val QUEUE_MS = 24 * 60 * 60 * 1000L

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

    fun line(name: String): String = "$name is out of reach: that waits until it's back."
}
