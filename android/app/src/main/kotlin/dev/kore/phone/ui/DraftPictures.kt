package dev.kore.phone.ui

import java.security.MessageDigest

/**
 * 0.3.14 (D5): the composer's pictures kept in step with the device's draft (`controls.draftFiles`
 * one way, `chat.setDraft` with `files` the other). Each picture is named by its bytes' SHA-256, so
 * it crosses the link once: one picked here goes up once (its upload named with it the first time),
 * one picked on another device comes here only as its thumbnail, and a message names one the device
 * holds by `draft:<sha256>`. The list is the whole draft's: a picture removed anywhere goes
 * everywhere.
 *
 * Pure: the caller says what the composer holds and what the device said, and sends what [toSay]
 * gives.
 */
class DraftPictures {
    data class Pic(val sha: String, val name: String, val mime: String, val size: Long)

    /** A picture in the composer, with its upload's id once it has one (a device's: its `draft:` ref). */
    data class Mine(val pic: Pic, val blobId: String?)

    /** What the device's list asks of the composer: pictures to show, and pictures gone (by hash). */
    data class Change(val add: List<Pic>, val remove: Set<String>)

    /** The device's list as far as this phone knows (null: not heard yet, or a change that failed). */
    var device: List<Pic>? = null
        private set

    /**
     * The device's list came. Pictures it dropped since its last list go here too, and those it
     * added that this phone doesn't hold show here; one added here and not said yet stays.
     */
    fun remote(list: List<Pic>, mine: List<Pic>): Change? {
        val before = device
        device = list
        if (before == list) return null
        val now = list.map { it.sha }.toSet()
        val held = mine.map { it.sha }.toSet()
        val gone = before.orEmpty().map { it.sha }.filter { it !in now && it in held }.toSet()
        val add = list.filter { it.sha !in held }
        return if (gone.isEmpty() && add.isEmpty()) null else Change(add, gone)
    }

    /**
     * What to say now for the composer's pictures: each with the upload it goes with, null where
     * the device holds it already. Null: nothing to say (the device has these, or hasn't been
     * heard, or a picture still uploads).
     */
    fun toSay(mine: List<Mine>): List<Pair<Pic, String?>>? {
        val known = device ?: return null
        val list = mine.take(MOST)
        if (list.map { it.pic } == known) return null
        val held = known.map { it.sha }.toSet()
        return list.map { m ->
            if (m.pic.sha in held) m.pic to null
            else m.pic to (m.blobId?.takeUnless { it.startsWith(REF) } ?: return null)
        }
    }

    /** Said: the device holds these now (its echo then changes nothing). */
    fun said(list: List<Pic>) { device = list }

    /** A change the device refused: its next list is taken as it is. */
    fun refused() { device = null }

    /** What a message names a picture by: `draft:<sha256>` when the device holds it, else its upload. */
    fun sendRef(pic: Pic?, blobId: String?): String? =
        if (pic != null && device.orEmpty().any { it.sha == pic.sha }) REF + pic.sha else blobId

    companion object {
        const val REF = "draft:"
        /** The most pictures one draft carries, each at most 12 MB (the device's caps). */
        const val MOST = 10
        const val SIZE_MAX = 12L * 1024 * 1024
        /** In a device's welcome caps: it keeps a draft's pictures. */
        const val CAP = "draftFiles"

        fun sha256(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}
