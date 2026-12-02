package dev.kore.phone.ui

import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.LineHeightSpan
import android.text.style.RelativeSizeSpan
import android.text.style.StyleSpan
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

/**
 * A message's sender as the Mac's link sends it (`LinkSender`): another chat's ask, a tag above
 * its box; or Kore's report of a chat's work, a whisper row (a wake's several on one ground).
 * The CLI read the full text; only the phone's view changes, as the Mac's does.
 */
object Senders {
    /** The reports a sender carries: a wake's, or the one it is. */
    fun chips(sender: JsonObject): List<JsonObject> =
        if (sender.str("kind") != "report") emptyList() else sender.objs("reports").ifEmpty { listOf(sender) }

    fun count(sender: JsonObject): Int = chips(sender).size.coerceAtLeast(1)

    /**
     * Its name as a chat on [device] sees it (a box's alias; null: the Mac): the device after it
     * when the sender runs on another ("Kore-main · Mac", "Deploy · mybox").
     */
    fun label(sender: JsonObject, device: String?): String {
        val name = sender.str("name").orEmpty()
        val from = sender.str("device")
        if (from == device) return name
        return if (from == null) "$name · Mac" else "$name · ${sender.str("deviceName") ?: from}"
    }

    /** "11:02 PM", from the sender's time. */
    fun time(sender: JsonObject): String {
        val ms = (sender["at"] as? JsonPrimitive)?.doubleOrNull ?: return ""
        return java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(ms.toLong()))
    }

    /** "warn", "err" or null: the outcome's colour (a card waiting, a CLI that ended). */
    fun tone(outcome: String?): String? = when (outcome) {
        "waiting on a card" -> "warn"
        "its CLI ended" -> "err"
        else -> null
    }

    /**
     * The whisper rows: per report, a dot when it needs you, the name, the outcome (amber or red
     * then), and the chat's last line; [whole] (a long press) adds the time.
     */
    fun reports(sender: JsonObject, device: String?, whole: Boolean, dim: Int, faint: Int, warn: Int, err: Int): CharSequence =
        SpannableStringBuilder().apply {
            for ((i, r) in chips(sender).withIndex()) {
                if (i > 0) append("\n")
                val color = when (tone(r.str("outcome"))) { "warn" -> warn; "err" -> err; else -> null }
                if (color != null) append("● ", ForegroundColorSpan(color), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                val nameAt = length
                append(label(r, device))
                setSpan(ForegroundColorSpan(dim), nameAt, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                setSpan(StyleSpan(android.graphics.Typeface.BOLD), nameAt, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                r.str("outcome")?.let { append("  "); append(it, ForegroundColorSpan(color ?: faint), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE) }
                r.str("last")?.let { append(" · $it") }
                if (whole) time(r).takeIf { it.isNotEmpty() }?.let { append(" · $it") }
            }
        }

    /** What a screen reader says for a whisper row. */
    fun spoken(sender: JsonObject, device: String?): String =
        chips(sender).joinToString(". ") { r -> listOfNotNull("Report from Kore: ${label(r, device)}", r.str("outcome"), r.str("last")).joinToString(", ") }

    /**
     * A message from another chat: its tag ("Kore-main", small and faint) on a line of its own
     * above the text, [gap] below it; the box's ground starts under the tag (`tagHeight`).
     */
    fun tagged(text: CharSequence, sender: JsonObject, device: String?, faint: Int, gap: Int): CharSequence =
        SpannableStringBuilder().apply {
            append(label(sender, device))
            setSpan(RelativeSizeSpan(TAG_SIZE), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            setSpan(ForegroundColorSpan(faint), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            append("\n")
            setSpan(Below(gap), 0, length, Spanned.SPAN_INCLUSIVE_EXCLUSIVE)
            append(text)
        }

    /** The tag line's height for a text of [textSize] px in [paint]. */
    fun tagHeight(paint: android.text.TextPaint, textSize: Float): Int {
        val p = android.text.TextPaint(paint).apply { this.textSize = textSize * TAG_SIZE }
        val fm = p.fontMetricsInt
        return fm.descent - fm.ascent
    }

    private const val TAG_SIZE = 0.85f

    /** Room under the tag's line: the gap above the box, and the box's top padding. */
    private class Below(val gap: Int) : LineHeightSpan {
        override fun chooseHeight(text: CharSequence, start: Int, end: Int, spanstartv: Int, lineHeight: Int, fm: android.graphics.Paint.FontMetricsInt) {
            val spanned = text as? Spanned ?: return
            if (spanned.getSpanStart(this) != start) return
            fm.descent += gap
            fm.bottom += gap
        }
    }
}
