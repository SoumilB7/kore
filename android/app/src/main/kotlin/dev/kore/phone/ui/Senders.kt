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

object Senders {
    fun chips(sender: JsonObject): List<JsonObject> =
        if (sender.str("kind") != "report") emptyList() else sender.objs("reports").ifEmpty { listOf(sender) }

    fun count(sender: JsonObject): Int = chips(sender).size.coerceAtLeast(1)

    fun label(sender: JsonObject, device: String?): String {
        val name = sender.str("name").orEmpty()
        val from = sender.str("device")
        if (from == device) return name
        return if (from == null) "$name · Mac" else "$name · ${sender.str("deviceName") ?: from}"
    }

    fun time(sender: JsonObject): String {
        val ms = (sender["at"] as? JsonPrimitive)?.doubleOrNull ?: return ""
        return java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(ms.toLong()))
    }

    fun tone(outcome: String?): String? = when (outcome) {
        "waiting on a card" -> "warn"
        "its CLI ended" -> "err"
        else -> null
    }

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

    fun spoken(sender: JsonObject, device: String?): String =
        chips(sender).joinToString(". ") { r -> listOfNotNull("Report from Kore: ${label(r, device)}", r.str("outcome"), r.str("last")).joinToString(", ") }

    fun tagged(text: CharSequence, sender: JsonObject, device: String?, faint: Int, gap: Int): CharSequence =
        SpannableStringBuilder().apply {
            append(label(sender, device))
            setSpan(RelativeSizeSpan(TAG_SIZE), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            setSpan(ForegroundColorSpan(faint), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            append("\n")
            setSpan(Below(gap), 0, length, Spanned.SPAN_INCLUSIVE_EXCLUSIVE)
            append(text)
        }

    fun tagHeight(paint: android.text.TextPaint, textSize: Float): Int {
        val p = android.text.TextPaint(paint).apply { this.textSize = textSize * TAG_SIZE }
        val fm = p.fontMetricsInt
        return fm.descent - fm.ascent
    }

    private const val TAG_SIZE = 0.85f

    private class Below(val gap: Int) : LineHeightSpan {
        override fun chooseHeight(text: CharSequence, start: Int, end: Int, spanstartv: Int, lineHeight: Int, fm: android.graphics.Paint.FontMetricsInt) {
            val spanned = text as? Spanned ?: return
            if (spanned.getSpanStart(this) != start) return
            fm.descent += gap
            fm.bottom += gap
        }
    }
}
