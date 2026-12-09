package dev.kore.phone.ui

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

object ControlModel {
    data class Family(val name: String, val versions: List<Pair<String, String>>) {
        val ids get() = versions.map { it.first }
        val versionless get() = versions.size == 1 && versions[0].second.isEmpty()
    }

    fun families(models: List<JsonObject>): List<Family> {
        data class Member(val id: String, val version: String, val label: String, val index: Int)
        val order = ArrayList<String>()
        val members = HashMap<String, MutableList<Member>>()
        val names = HashMap<String, String>()
        models.forEachIndexed { i, m ->
            val id = m.str("id") ?: return@forEachIndexed
            val name = m.str("name") ?: id
            val (whole, version) = split(name)
            val cut = whole.indexOf(" · ")
            val family = if (version != null && cut > 0) whole.substring(0, cut) else whole
            val tail = if (version != null && cut > 0) whole.substring(cut) else ""
            val key = if (version == null) "\u0000$id" else family
            if (key !in members) { order += key; names[key] = if (version == null) name else family }
            members.getOrPut(key) { mutableListOf() } += Member(id, version ?: "", if (version == null) "" else version + tail, i)
        }
        return order.map { key ->
            val sorted = members.getValue(key).sortedWith { a, b ->
                when {
                    newer(a.version, b.version) -> -1
                    newer(b.version, a.version) -> 1
                    else -> a.index - b.index
                }
            }
            Family(names.getValue(key), sorted.map { it.id to it.label })
        }
    }

    fun current(families: List<Family>, modelId: String?): Pair<String, String>? {
        for (f in families) f.versions.firstOrNull { it.first == modelId }?.let { return f.name to it.second }
        return null
    }

    fun split(name: String): Pair<String, String?> {
        fun sep(c: Char) = c == ' ' || c == '-' || c == '_'
        val pieces = ArrayList<Pair<String, String>>()
        var i = 0
        while (i < name.length) {
            var w = i
            while (w < name.length && sep(name[w])) w++
            var e = w
            while (e < name.length && !sep(name[e])) e++
            pieces += name.substring(i, w) to name.substring(w, e)
            i = e
        }
        val at = pieces.indexOfFirst { (_, word) ->
            word.isNotEmpty() && word.split('.').all { it.isNotEmpty() && it.length <= 6 && it.all { c -> c in '0'..'9' } }
        }
        if (at < 0) return name to null
        val version = pieces[at].second
        pieces.removeAt(at)
        if (at == 0 && pieces.isNotEmpty()) pieces[0] = "" to pieces[0].second
        val family = pieces.joinToString("") { it.first + it.second }.trim()
        return if (family.isEmpty()) name to null else family to version
    }

    fun newer(a: String, b: String): Boolean {
        val x = a.split('.').map { it.toIntOrNull() ?: 0 }
        val y = b.split('.').map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(x.size, y.size)) {
            val p = x.getOrElse(i) { 0 }
            val q = y.getOrElse(i) { 0 }
            if (p != q) return p > q
        }
        return false
    }

    data class Effort(val level: String, val offered: Boolean)

    private val KNOWN_EFFORTS = listOf("none", "minimal", "low", "medium", "high", "xhigh", "max")

    fun efforts(snapshot: JsonObject?, provider: String?, model: JsonObject?): List<Effort> {
        val offered = model?.strs("efforts").orEmpty()
        if (offered.isEmpty()) return emptyList()
        val cli = snapshot?.objs("clis")?.firstOrNull { it.str("provider") == provider }
        val listed = cli?.strs("effortScale").orEmpty().ifEmpty {
            val all = cli?.objs("models").orEmpty().flatMap { it.strs("efforts") }.distinct()
            if (all.all { it in KNOWN_EFFORTS }) all.sortedBy { KNOWN_EFFORTS.indexOf(it) } else all
        }
        val scale = listed.ifEmpty { offered }
        return scale.map { Effort(it, it in offered) }
    }

    fun effortFallback(current: String?, offered: List<String>, scale: List<String>): String? {
        if (current == null || offered.isEmpty()) return null
        if (current in offered) return current
        fun rank(l: String) = scale.indexOf(l).let { if (it < 0) Int.MAX_VALUE else it }
        val sorted = offered.sortedBy(::rank)
        val at = scale.indexOf(current)
        if (at < 0) return sorted[0]
        return sorted.lastOrNull { rank(it) < at } ?: sorted[0]
    }

    fun modelChip(models: List<JsonObject>, modelId: String?, fallbackName: String?, effort: String?): String? {
        val name = models.firstOrNull { it.str("id") == modelId }?.str("name") ?: fallbackName ?: return null
        return if (effort.isNullOrEmpty()) name else "$name · $effort"
    }

    fun models(snapshot: JsonObject?, provider: String?): List<JsonObject> =
        snapshot?.objs("clis")?.firstOrNull { it.str("provider") == provider }?.objs("models").orEmpty()

    fun word(s: String) = s.replaceFirstChar { it.uppercase() }

    data class RescueLine(val key: String, val text: String, val actions: List<String>, val warn: Boolean = false)

    fun rescue(rescue: JsonObject?, time: (Long) -> String): List<RescueLine> {
        if (rescue == null) return emptyList()
        val out = ArrayList<RescueLine>()
        when (rescue.str("connection")) {
            "stalled" -> out += RescueLine("stalled", "No response · the connection may have dropped", listOf("retry", "stop"), warn = true)
            "offline" -> out += RescueLine("offline", "Offline · waiting for the network", emptyList(), warn = true)
        }
        idOf(rescue, "retryTurn")?.let { out += RescueLine("retry:$it", "The turn didn't finish", listOf("retryTurn")) }
        idOf(rescue, "sleptTurn")?.let { out += RescueLine("slept:$it", "Stopped while the Mac slept", listOf("continue")) }
        val at = long(rescue, "continuesAt")
        val sends = rescue.str("sendsAtReset")?.lineSequence()?.firstOrNull()
        if (at != null) out += RescueLine(
            "continues",
            if (sends != null) "“$sends” · sends ${time(at)}" else "Continues ${time(at)}",
            listOf("cancelContinue"),
        )
        return out
    }

    fun limitReset(rescue: JsonObject?): Long? = rescue?.let { long(it, "limitReset") }

    private fun long(o: JsonObject, key: String): Long? = (o[key] as? JsonPrimitive)?.longOrNull
    private fun idOf(o: JsonObject, key: String): String? = o.str(key) ?: o.obj(key)?.let { it.str("turnId") ?: it.str("id") }

    sealed class Segment {
        data class Group(val group: JsonObject, val tabs: List<JsonObject>) : Segment()
        data class Tab(val tab: JsonObject) : Segment()
    }

    fun segments(window: JsonObject): List<Segment> {
        val groups = window.objs("groups").associateBy { it.str("id") }
        val out = ArrayList<Segment>()
        for (tab in window.objs("tabs")) {
            val g = tab.str("groupId")?.let { groups[it] }
            val last = out.lastOrNull()
            when {
                g == null -> out += Segment.Tab(tab)
                last is Segment.Group && last.group.str("id") == g.str("id") -> out[out.size - 1] = last.copy(tabs = last.tabs + tab)
                else -> out += Segment.Group(g, listOf(tab))
            }
        }
        return out
    }

    fun bucket(at: Long, now: Long, zone: java.time.ZoneId = java.time.ZoneId.systemDefault()): String {
        val day = java.time.Instant.ofEpochMilli(at).atZone(zone).toLocalDate()
        val today = java.time.Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
        return when {
            !day.isBefore(today) -> "Today"
            day.isAfter(today.minusDays(7)) -> "This week"
            else -> "Earlier"
        }
    }

    fun parentOf(path: String?): String {
        val p = path?.trim('/')?.removePrefix("~")?.trim('/') ?: return ""
        val cut = p.lastIndexOf('/')
        return if (cut <= 0) "~" else "~/" + p.substring(0, cut)
    }
}
