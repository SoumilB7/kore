package dev.kore.phone.ui

import android.app.Activity
import dev.kore.link.node.Control
import kotlinx.serialization.json.JsonObject

object CloseHold {
    fun reason(chat: JsonObject, draft: String? = null, files: Int = 0): String? {
        val background = Waiting.of(chat)
        return when {
            chat.bool("running") || chat.str("state") == "working" || (chat["queued"].int() ?: 0) > 0 -> "It's working: stop it first."
            chat.obj("rescue")?.str("connection") == "offline" -> "A message in it waits for the network."
            chat.objs("cards").isNotEmpty() || chat.str("state") == "needsYou" -> "A card in it waits for an answer."
            !draft.isNullOrBlank() -> "Its message isn't sent yet."
            files > 0 -> "Its attachments aren't sent yet."
            (background?.agents ?: 0) > 0 -> "Its sub-agents are running."
            (background?.commands ?: 0) > 0 -> "Commands it started still run."
            else -> null
        }
    }

    fun offered(chat: JsonObject, box: Boolean): Boolean {
        val can = chat.obj("can")
        return can?.bool("close") == true || (box && can?.containsKey("close") != true)
    }
}

fun Activity.closeChat(chat: JsonObject, draft: String? = null, files: Int = 0, done: () -> Unit = {}) {
    val id = chat.str("id") ?: return
    CloseHold.reason(chat, draft, files)?.let { return Quiet.say(this, it) }
    act(Control.close(id)) { done() }
}
