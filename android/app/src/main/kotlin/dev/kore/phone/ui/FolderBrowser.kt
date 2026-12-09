package dev.kore.phone.ui

import kotlinx.serialization.json.JsonObject

class FolderBrowser {
    companion object {
        const val KEEP = 32

        fun nameProblem(name: String, siblings: List<String>): String? = when {
            name.isBlank() -> "Name the folder."
            '/' in name || '\u0000' in name || name.any { it == '\n' || it == '\r' } -> "One name, no slashes."
            name.startsWith(".") -> "Not a hidden folder."
            name.toByteArray().size > 255 -> "Too long."
            siblings.any { it == name } -> "$name is already there."
            else -> null
        }

        fun shown(path: String, home: String?): String = when {
            home == null -> path
            path == home -> "~"
            path.startsWith(home.trimEnd('/') + "/") -> "~/" + path.removePrefix(home.trimEnd('/') + "/")
            else -> path
        }
    }

    data class Listing(val folders: List<String>, val more: Boolean)

    var home: String? = null
        private set
    var path: String? = null
        private set
    var reading: String? = null
        private set
    var problem: String? = null
        private set
    var unsupported = false
        private set

    private val kept = object : LinkedHashMap<String, Listing>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Listing>) = size > KEEP
    }

    val folders: List<String> get() = path?.let { kept[it]?.folders }.orEmpty()
    val more: Boolean get() = path?.let { kept[it]?.more } == true
    val started: Boolean get() = path != null || reading != null || unsupported

    val canOpen: Boolean get() = path != null && reading == null

    val failedFirst: Boolean get() = path == null && reading == null && !unsupported

    val canGoUp: Boolean get() = path.let { p -> p != null && p != home && parentOf(p) != null }

    fun go(to: String?): Boolean {
        problem = null
        val target = to ?: home
        if (target != null) kept[target]?.let { path = target; reading = null; return false }
        reading = target ?: ""
        return true
    }

    fun into(name: String): String? = path?.let { child(it, name) }

    fun up(): String? = if (canGoUp) parentOf(path!!) else null

    fun listed(asked: String?, result: JsonObject) {
        val current = reading == (asked ?: "") || (asked == null && reading == home)
        if (!result.bool("ok")) {
            if (!current) return
            reading = null
            if (path == null) { home = null; kept.clear() }
            val code = result.str("code")
            if (code == "denied.control" || (code == "invalid" && path == null)) unsupported = true
            else problem = result.str("message") ?: refusalWords(code)
            return
        }
        val at = result.str("path") ?: asked ?: return
        if (asked == null && home == null) home = at
        kept[at] = Listing(
            result.objs("entries").filter { it.str("kind") == "dir" || (it.str("kind") == "link" && it.bool("dir")) }.mapNotNull { it.str("name") },
            result.bool("more"),
        )
        if (current) { path = at; reading = null }
    }

    fun made(name: String, at: String? = path) {
        val parent = at ?: return
        val listing = kept[parent]
        if (listing != null && name !in listing.folders) {
            kept[parent] = listing.copy(folders = (listing.folders + name).sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it }))
        }
        val inside = child(parent, name)
        kept[inside] = Listing(emptyList(), false)
        path = inside
        reading = null
        problem = null
    }

    fun refused(line: String) { problem = line }

    private fun child(parent: String, name: String) = if (parent == "/") "/$name" else "${parent.trimEnd('/')}/$name"

    private fun parentOf(p: String): String? {
        val trimmed = p.trimEnd('/')
        if (trimmed.isEmpty()) return null
        val cut = trimmed.lastIndexOf('/')
        return if (cut <= 0) "/" else trimmed.substring(0, cut)
    }
}
