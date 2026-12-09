package dev.kore.phone.ui

import android.content.Context
import android.graphics.Typeface
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.AbsoluteSizeSpan
import android.text.style.ForegroundColorSpan
import android.text.style.ImageSpan
import android.text.style.StyleSpan
import android.text.style.TypefaceSpan
import android.view.Gravity
import android.view.View
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import kotlinx.serialization.json.JsonObject

data class Waiting(val agents: Int, val commands: Int) {
    val words: String
        get() = listOfNotNull("Waiting on a sub-agent".takeIf { agents > 0 }, "Waiting on a command".takeIf { commands > 0 }).joinToString(", ")

    companion object {
        fun of(chat: JsonObject?): Waiting? {
            val b = chat?.obj("background") ?: return null
            val agents = maxOf(0, b["agents"].int() ?: 0)
            val commands = maxOf(0, b["commands"].int() ?: 0)
            return if (agents > 0 || commands > 0) Waiting(agents, commands) else null
        }

        fun promptOnly(chat: JsonObject?): Boolean {
            val w = of(chat) ?: return false
            return w.agents == 0 && w.commands > 0 && (chat?.bool("running") != true || chat.str("state") == "needsYou")
        }
    }
}

class PromptMark(context: Context) : View(context) {
    private val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
        style = android.graphics.Paint.Style.STROKE
        strokeCap = android.graphics.Paint.Cap.ROUND
        strokeJoin = android.graphics.Paint.Join.ROUND
    }
    private val point = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply { color = Tone.warn }
    private var shown = true
    var needsYou = false
        set(v) { if (field != v) { field = v; invalidate() } }
    var tint = Tone.dim
        set(v) { if (field != v) { field = v; invalidate() } }
    var ring = Tone.l1
        set(v) { if (field != v) { field = v; invalidate() } }
    private val ringPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val tick = object : Runnable {
        override fun run() {
            shown = !shown
            invalidate()
            if (isAttachedToWindow && Motion.scale > 0f) postDelayed(this, if (shown) ON_MS else OFF_MS)
        }
    }

    init {
        contentDescription = "Background commands running"
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        shown = true
        if (Motion.scale > 0f) postDelayed(tick, ON_MS)
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(tick)
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: android.graphics.Canvas) {
        val u = minOf(width, height) / 14f
        val ox = (width - 14f * u) / 2f
        val oy = (height - 14f * u) / 2f
        paint.color = tint
        paint.strokeWidth = 1.5f * u
        val chevron = android.graphics.Path().apply {
            moveTo(ox + 1.8f * u, oy + 3.6f * u); lineTo(ox + 6f * u, oy + 7f * u); lineTo(ox + 1.8f * u, oy + 10.4f * u)
        }
        canvas.drawPath(chevron, paint)
        if (shown) canvas.drawLine(ox + 7.4f * u, oy + 10.9f * u, ox + 12.4f * u, oy + 10.9f * u, paint)
        if (needsYou) {
            ringPaint.color = ring
            canvas.drawCircle(ox + 10.5f * u, oy + 3.5f * u, 3.5f * u, ringPaint)
            canvas.drawCircle(ox + 10.5f * u, oy + 3.5f * u, 2.4f * u, point)
        }
    }

    companion object {
        const val ON_MS = 605L
        const val OFF_MS = 495L
    }
}

private const val TERMINAL = ">_"
private const val TERMINAL_SP = 10.5f

fun Context.waitingPrefix(w: Waiting): CharSequence = SpannableStringBuilder().apply {
    if (w.agents > 0) {
        val d = getDrawable(dev.kore.phone.R.drawable.i_waiting_agent)!!.mutate().apply { setBounds(0, 0, dp(16), dp(16)) }
        append("￼", ImageSpan(d, ImageSpan.ALIGN_CENTER), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        append(" ")
    }
    if (w.commands > 0) {
        val start = length
        append(TERMINAL)
        setSpan(TypefaceSpan("monospace"), start, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        setSpan(StyleSpan(Typeface.BOLD), start, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        setSpan(AbsoluteSizeSpan(TERMINAL_SP.toInt().coerceAtLeast(10), true), start, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        setSpan(ForegroundColorSpan(Tone.dim), start, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        append(" ")
    }
    append(" ")
}

fun Context.waitingSymbols(): LinearLayout = LinearLayout(this).apply {
    orientation = LinearLayout.HORIZONTAL
    gravity = Gravity.CENTER_VERTICAL
    isClickable = false
    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
    addView(ImageView(context).apply { setImageResource(dev.kore.phone.R.drawable.i_waiting_agent) },
        LinearLayout.LayoutParams(dp(16), dp(16)))
    addView(TextView(context).apply {
        text = TERMINAL
        textSize = TERMINAL_SP
        typeface = Typeface.create(Typeface.MONOSPACE, 600, false)
        setTextColor(Tone.dim)
        includeFontPadding = false
    }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { marginStart = dp(4) })
}

fun LinearLayout.showWaiting(w: Waiting?) {
    visibility = if (w == null) View.GONE else View.VISIBLE
    if (w == null) return
    getChildAt(0).visibility = if (w.agents > 0) View.VISIBLE else View.GONE
    getChildAt(1).visibility = if (w.commands > 0) View.VISIBLE else View.GONE
    (getChildAt(1).layoutParams as LinearLayout.LayoutParams).marginStart = if (w.agents > 0) context.dp(4) else 0
    contentDescription = w.words
}
