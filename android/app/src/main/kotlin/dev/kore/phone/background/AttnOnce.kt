package dev.kore.phone.background

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * One alert per box card or turn end, on a phone linked both to the box and to a Mac that passes
 * it on (the Mac's copy names the box and its chat there, `via`). Whichever device tells it first
 * raises it; the other's copy stays quiet. One for every device's [Notifier].
 */
class AttnOnce(private val turnsKept: Int = 512) {
    /** Open cards raised, by where they live ("node/chatId/cardId"): the device that holds each. */
    private val cards = HashMap<String, String>()
    /** Turn ends already heard, by where they live ("node/chatId/turnId"), oldest first. */
    private val turns = LinkedHashSet<String>()

    /** Where a card lives, as its [claim] key. */
    fun card(node: String, item: JsonObject): String? = item.str("cardId")?.let { "${origin(node, item) ?: return null}/$it" }

    /** A card [node] tells: true when no other device already holds it. */
    @Synchronized fun claim(key: String, node: String): Boolean {
        val holder = cards.getOrPut(key) { node }
        return holder == node
    }

    /** [node]'s card was answered or went: another device may raise it again. */
    @Synchronized fun release(key: String, node: String) {
        if (cards[key] == node) cards.remove(key)
    }

    /** [node]'s link ended: everything it held. */
    @Synchronized fun releaseAll(node: String) {
        cards.values.removeAll { it == node }
    }

    /** A turn end [node] tells: true the first time it's heard from any device. */
    @Synchronized fun turn(node: String, turn: JsonObject): Boolean {
        val id = turn.str("turnId") ?: return true
        val key = "${origin(node, turn) ?: return true}/$id"
        if (!turns.add(key)) return false
        if (turns.size > turnsKept) turns.remove(turns.first())
        return true
    }

    /** A turn end's alert: the device and chat that show it, and when the turn ended. */
    data class Alert(val node: String, val chatId: String, val at: Double)

    /** Each chat's turn-end alert up now, by where the chat lives. */
    private val alerts = HashMap<String, Alert>()

    /** [node] alerted [turn]'s end. */
    @Synchronized fun alerted(node: String, turn: JsonObject) {
        val key = origin(node, turn) ?: return
        alerts[key] = Alert(node, turn.str("chatId") ?: return, turn.at())
    }

    /** [node]'s [chatId] needs you now: that alert gave way to it. */
    @Synchronized fun needs(node: String, chatId: String) {
        alerts.values.removeAll { it.node == node && it.chatId == chatId }
    }

    /** [node] says its [chatId]'s turn ends up to [at] were seen (`attn.event seen`): the alert to take down, if one is up. */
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
