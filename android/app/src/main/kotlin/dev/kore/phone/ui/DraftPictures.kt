package dev.kore.phone.ui

import java.security.MessageDigest

class DraftPictures {
    data class Pic(val sha: String, val name: String, val mime: String, val size: Long)

    data class Mine(val pic: Pic, val blobId: String?)

    data class Change(val add: List<Pic>, val remove: Set<String>)

    var device: List<Pic>? = null
        private set
    private val incoming = HashSet<String>()

    @Synchronized fun remote(list: List<Pic>, mine: List<Pic>): Change? {
        val before = device
        device = list
        if (before == list) return null
        val now = list.map { it.sha }.toSet()
        incoming.retainAll(now)
        val held = mine.map { it.sha }.toSet()
        val gone = before.orEmpty().map { it.sha }.filter { it !in now && it in held }.toSet()
        val add = list.filter { it.sha !in held && it.sha !in incoming }
        incoming += add.map { it.sha }
        return if (gone.isEmpty() && add.isEmpty()) null else Change(add, gone)
    }

    @Synchronized fun wanted(sha: String): Boolean = device.orEmpty().any { it.sha == sha }

    @Synchronized fun landed(sha: String) { incoming.remove(sha) }

    @Synchronized fun toSay(mine: List<Mine>): List<Pair<Pic, String?>>? {
        val known = device ?: return null
        if (incoming.isNotEmpty()) return null
        val list = mine.take(MOST)
        if (list.map { it.pic } == known) return null
        val held = known.map { it.sha }.toSet()
        return list.map { m ->
            if (m.pic.sha in held) m.pic to null
            else m.pic to (m.blobId?.takeUnless { it.startsWith(REF) } ?: return null)
        }
    }

    @Synchronized fun said(list: List<Pic>) { device = list }

    @Synchronized fun refused() {
        device = null
        incoming.clear()
    }

    fun sendRef(pic: Pic?, blobId: String?): String? =
        if (pic != null && device.orEmpty().any { it.sha == pic.sha }) REF + pic.sha else blobId

    companion object {
        const val REF = "draft:"
        const val MOST = 10
        const val SIZE_MAX = 12L * 1024 * 1024
        const val CAP = "draftFiles"

        fun sha256(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}
