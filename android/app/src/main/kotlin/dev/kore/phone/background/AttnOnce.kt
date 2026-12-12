package dev.kore.phone.background

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonPrimitive

class AttnOnce(private val turnsKept: Int = 512) {
    private val cards = HashMap<String, String>()
    private val turns = LinkedHashSet<String>()

    fun card(node: String, item: JsonObject): String? = item.str("cardId")?.let { "${origin(node, item) ?: return null}/$it" }

    @Synchronized fun claim(key: String, node: String): Boolean {
        val holder = cards.getOrPut(key) { node }
        return holder == node
    }

    @Synchronized fun release(key: String, node: String) {
        if (cards[key] == node) cards.remove(key)
    }

    @Synchronized fun releaseAll(node: String) {
        cards.values.removeAll { it == node }
    }

    @Synchronized fun turn(node: String, turn: JsonObject): Boolean {
        val id = turn.str("turnId") ?: return true
        val key = "${origin(node, turn) ?: return true}/$id"
        if (!turns.add(key)) return false
        if (turns.size > turnsKept) turns.remove(turns.first())
        return true
    }

    data class Alert(val node: String, val chatId: String, val at: Double)

    private val alerts = HashMap<String, Alert>()

    @Synchronized fun alerted(node: String, turn: JsonObject) {
        val key = origin(node, turn) ?: return
        alerts[key] = Alert(node, turn.str("chatId") ?: return, turn.at())
    }

    @Synchronized fun needs(node: String, chatId: String) {
        alerts.values.removeAll { it.node == node && it.chatId == chatId }
    }

    @Synchronized fun seen(node: String, chatId: String, at: Double): Alert? {
        val key = "${node.lowercase()}/$chatId"
        val alert = alerts[key]?.takeIf { it.at <= at } ?: return null
        alerts.remove(key)
        return alert
    }

    private fun JsonObject.at() = (this["at"] as? kotlinx.serialization.json.JsonPrimitive)?.doubleOrNull ?: 0.0

    private fun origin(node: String, entry: JsonObject): String? {
        val via = entry["via"] as? JsonObject
        val viaNode = via?.str("node")
        val viaChat = via?.str("chatId")
        if (viaNode != null && viaChat != null) return "${viaNode.lowercase()}/$viaChat"
        return entry.str("chatId")?.let { "${node.lowercase()}/$it" }
    }

    private fun JsonObject.str(key: String) = this[key]?.jsonPrimitive?.contentOrNull
}
