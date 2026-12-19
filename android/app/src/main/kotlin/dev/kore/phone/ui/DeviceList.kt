package dev.kore.phone.ui

import dev.kore.phone.background.Notifier
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.longOrNull

object DeviceList {
    enum class Cue { NONE, NEEDS, WORKING, FAILED }

    data class Chip(val windowId: String, val name: String, val chats: Int, val path: String? = null, val needs: Boolean = false)

    data class Row(
        val key: String,
        val chatId: String?,
        val windowId: String?,
        val boardIds: List<String>?,
        val title: String,
        val provider: String?,
        val age: String,
        val line: String,
        val cue: Cue,
        val unread: Boolean,
        val waiting: Waiting? = null,
        val prompt: Boolean = false,
        val arsenal: Boolean = false,
        val arsenalTier: String? = null,
        val pinKeys: List<String> = emptyList(),
        val pinned: Boolean = false,
        val reminded: Boolean = false,
    )

    interface Seen {
        fun unread(chatId: String, at: Long?): Boolean
    }

    fun interface Pins {
        fun pinned(key: String): Boolean

        companion object {
            val NONE = Pins { false }
        }
    }

    fun pinKeys(chat: JsonObject): List<String> =
        listOfNotNull(chat.str("sessionId")?.ifBlank { null }?.let { "s:$it" }, chat.str("id")?.let { "c:$it" }, chat.str("id")?.let { "s:$it" })

    fun historyPinKeys(row: JsonObject): List<String> {
        val id = row.str("id") ?: return emptyList()
        val session = row.str("sessionId")?.ifBlank { null } ?: return listOf("s:$id", "c:$id")
        return listOf("s:$session", "c:$id", "s:$id").distinct()
    }

    fun historyKeys(row: JsonObject): List<String> = listOfNotNull(row.str("sessionId")?.ifBlank { null }, row.str("id"))

    fun own(snapshot: JsonObject): JsonObject {
        val chats = snapshot.objs("chats")
        val boxChats = chats.filter { !it.str("device").isNullOrBlank() }.mapNotNull { it.str("id") }.toSet()
        if (boxChats.isEmpty()) return snapshot
        val windows = snapshot.objs("windows").filterNot { w ->
            val ids = chatsIn(w, chats).mapNotNull { it.str("id") } +
                boardsIn(w).flatMap { b -> b.obj("board")?.objs("sections").orEmpty().flatMap { it.strs("chatIds") } }
            ids.isNotEmpty() && ids.all { it in boxChats }
        }
        return JsonObject(snapshot + mapOf("windows" to JsonArray(windows), "chats" to JsonArray(chats.filterNot { it.str("id") in boxChats })))
    }

    fun chips(snapshot: JsonObject): List<Chip> {
        val chats = snapshot.objs("chats")
        return snapshot.objs("windows").mapNotNull { w ->
            val id = w.str("id") ?: return@mapNotNull null
            val mine = chatsIn(w, chats)
            Chip(id, w.str("name") ?: "Window", mine.size + boardsIn(w).size, w.str("path"), mine.any { it.str("state") == "needsYou" })
        }
    }

    fun chipSuffixes(chips: List<Chip>): List<String?> {
        val byName = chips.groupBy { it.name }
        return chips.map { c ->
            val twins = byName.getValue(c.name)
            if (twins.size < 2) return@map null
            val parts = { x: Chip -> x.path.orEmpty().trimEnd('/').split('/').dropLast(1).filter { it.isNotEmpty() } }
            val one = parts(c).lastOrNull()
            if (one != null && twins.count { parts(it).lastOrNull() == one } == 1) one
            else parts(c).takeLast(2).joinToString("/").ifEmpty { null }
        }
    }

    fun rows(snapshot: JsonObject, window: String?, now: Long, seen: Seen, pins: Pins = Pins.NONE): List<Row> {
        val chats = snapshot.objs("chats")
        val byId = chats.associateBy { it.str("id") }
        val windows = snapshot.objs("windows")
        val many = window == null && windows.size > 1
        data class Made(val row: Row, val rank: Int, val at: Long, val order: Int)
        val made = ArrayList<Made>()
        for (w in windows) {
            val wid = w.str("id") ?: continue
            if (window != null && wid != window) continue
            val prefix = if (many) "${w.str("name") ?: "Window"} · " else ""
            for (chat in chatsIn(w, chats)) {
                val row = chatRow(chat, wid, prefix, many, now, seen, pins) ?: continue
                made += Made(row, rank(row.cue), lastAt(chat) ?: Long.MIN_VALUE, made.size)
            }
            for (board in boardsIn(w)) {
                val ids = board.obj("board")?.objs("sections").orEmpty().flatMap { it.strs("chatIds") }
                val members = ids.mapNotNull { byId[it] }
                val states = members.map { m -> cue(m.str("state")).let { if (it == Cue.NONE && Waiting.of(m) != null) Cue.WORKING else it } }
                val cue = states.minByOrNull(::rank) ?: Cue.NONE
                val at = members.mapNotNull(::lastAt).maxOrNull()
                val count = if (ids.size == 1) "1 chat" else "${ids.size} chats"
                val line = prefix + when (cue) {
                    Cue.NEEDS -> "$count · needs you"
                    Cue.WORKING -> "$count · working"
                    Cue.FAILED -> "$count · failed"
                    Cue.NONE -> count
                }
                val row = Row(
                    key = "b:${board.str("id")}", chatId = null, windowId = wid, boardIds = ids, title = "▦  " + (board.str("title") ?: "Board"),
                    provider = null, age = if (cue == Cue.WORKING) "now" else age(at, now), line = line, cue = cue, unread = false,
                )
                made += Made(row, rank(cue), at ?: Long.MIN_VALUE, made.size)
            }
        }
        return made.sortedWith(compareBy<Made> { !it.row.pinned }.thenBy { it.rank }.thenByDescending { it.at }.thenBy { it.order }).map { it.row }
    }

    fun chatRow(chat: JsonObject, wid: String?, prefix: String, many: Boolean, now: Long, seen: Seen, pins: Pins = Pins.NONE): Row? {
        val id = chat.str("id") ?: return null
        val pinKeys = pinKeys(chat)
        val at = lastAt(chat)
        val waiting = Waiting.of(chat)
        val needs = needs(chat)
        val cue = if (needs != null) Cue.NEEDS else cue(chat.str("state")).let { if (it == Cue.NONE && waiting != null) Cue.WORKING else it }
        val line = when (cue) {
            Cue.NEEDS -> needs.orEmpty()
            Cue.WORKING -> "Working"
            Cue.FAILED -> if (chat.str("state") == "stuck") "Stuck" else "Failed"
            Cue.NONE -> prefix + (chat.str("last") ?: "")
        }.let { if (cue != Cue.NONE && many) prefix + it else it }.trimEnd(' ', '·')
        val row = Row(
            key = "c:$id", chatId = id, windowId = wid, boardIds = null, title = chat.str("title") ?: "Chat",
            provider = chat.str("provider"), age = if (cue == Cue.WORKING) "now" else age(at, now), line = line, cue = cue,
            unread = cue == Cue.NONE && seen.unread(id, at),
            waiting = if (Waiting.promptOnly(chat)) waiting?.let { w -> Waiting(w.agents, 0).takeIf { it.agents > 0 } } else waiting,
            prompt = Waiting.promptOnly(chat),
            arsenal = arsenalOn(chat.str("arsenal")),
            arsenalTier = chat.str("arsenal")?.takeIf { arsenalOn(it) },
            pinKeys = pinKeys,
            pinned = pinKeys.any(pins::pinned),
            reminded = Reminders.came(chat),
        )
        return row
    }

    fun needs(chat: JsonObject): String? {
        val card = chat.objs("cards").firstOrNull()
        if (card == null && chat.str("state") != "needsYou") return null
        return Notifier.ask(card?.str("kind")?.let { if (it == "questions") "question" else it })
    }

    fun needsByKey(snapshot: JsonObject?): Map<String, String> =
        snapshot?.objs("chats").orEmpty().flatMap { c -> needs(c)?.let { words -> chatKeys(c).map { it to words } }.orEmpty() }.toMap()

    fun chatKeys(chat: JsonObject): List<String> = listOfNotNull(chat.str("sessionId")?.ifBlank { null }, chat.str("id"))

    fun age(at: Long?, now: Long): String {
        at ?: return ""
        val m = (now - at) / 60_000
        return when {
            m < 1 -> "now"
            m < 60 -> "$m m"
            m < 24 * 60 -> "${m / 60} h"
            m < 48 * 60 -> "yesterday"
            else -> "${m / 1440} d"
        }
    }

    private fun rank(cue: Cue) = when (cue) {
        Cue.NEEDS -> 0
        Cue.WORKING -> 1
        Cue.FAILED -> 2
        Cue.NONE -> 3
    }

    private fun cue(state: String?) = when (state) {
        "needsYou" -> Cue.NEEDS
        "working" -> Cue.WORKING
        "failed", "stuck" -> Cue.FAILED
        else -> Cue.NONE
    }

    private fun lastAt(chat: JsonObject): Long? = (chat["lastAt"] as? kotlinx.serialization.json.JsonPrimitive)?.longOrNull

    private fun chatsIn(w: JsonObject, chats: List<JsonObject>): List<JsonObject> {
        val byId = chats.associateBy { it.str("id") }
        val tabs = w.objs("tabs").filter { it.str("kind") == "chat" || it.str("kind") == "agent" }.mapNotNull { byId[it.str("chatId")] }
        if (tabs.isNotEmpty() || w.objs("tabs").any { it.str("kind") == "board" }) return tabs
        return chats.filter { it.str("windowId") == w.str("id") }
    }

    private fun boardsIn(w: JsonObject) = w.objs("tabs").filter { it.str("kind") == "board" }
}

fun arsenalOn(tier: String?): Boolean = tier != null && tier != "off"

fun logoTint(tier: String?): Int? = if (arsenalOn(tier)) arsenalTint(tier) else null

fun workTint(provider: String?, tier: String?): Int =
    if (arsenalOn(tier)) arsenalTint(tier) else if (provider == "codex") Tone.spinCodex else Tone.spinClaude
