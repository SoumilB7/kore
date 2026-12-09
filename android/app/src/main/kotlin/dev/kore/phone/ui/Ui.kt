package dev.kore.phone.ui

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.TextView

object K {
    val bg = Tone.bg
    val surface = Tone.l1
    val hover = Tone.l2
    val raised = Tone.l3
    val line = Tone.hair
    val text = Tone.text
    val dim = Tone.dim
    val faint = Tone.faint
    val accent = Tone.accent
    val onAccent = Tone.onAccent
    val ok = Tone.ok
    val warn = Tone.warn
    val err = Tone.err
    val claude = Tone.spinClaude
    val b200 = Tone.b200
    val b400 = Tone.b400
}

fun Context.dp(v: Int) = (v * resources.displayMetrics.density).toInt()

fun Context.label(text: CharSequence = "", size: Float = 15f, color: Int = K.text, bold: Boolean = false, mono: Boolean = false) =
    TextView(this).apply {
        this.text = text
        textSize = size
        setTextColor(color)
        if (bold) setTypeface(typeface, Typeface.BOLD)
        if (mono) typeface = Typeface.MONOSPACE
    }

fun Context.column(padding: Int = 0) = LinearLayout(this).apply {
    orientation = LinearLayout.VERTICAL
    setPadding(dp(padding), dp(padding), dp(padding), dp(padding))
}

fun Context.rounded(color: Int, radius: Int = 10, stroke: Int? = null) = GradientDrawable().apply {
    setColor(color)
    cornerRadius = dp(radius).toFloat()
    stroke?.let { setStroke(dp(1), it) }
}

fun View.pressable(radius: Int = 10): View {
    val mask = context.rounded(Color.WHITE, radius)
    background = RippleDrawable(ColorStateList.valueOf(0x1A6AB1E7), background, mask)
    return this
}

fun Context.switchTrack(on: Boolean): View = android.widget.FrameLayout(this).apply {
    background = shape(if (on) Tone.accent else Tone.l3, 13)
    minimumWidth = dp(44)
    minimumHeight = dp(26)
    addView(View(context).apply { background = shape(if (on) Tone.knobOn else Tone.knobOff, 10); elevation = dp(1).toFloat() },
        android.widget.FrameLayout.LayoutParams(dp(20), dp(20), Gravity.CENTER_VERTICAL or if (on) Gravity.END else Gravity.START).apply { setMargins(dp(3), 0, dp(3), 0) })
    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
}

fun View.switchSemantics(title: String, on: Boolean) {
    contentDescription = title
    accessibilityDelegate = object : View.AccessibilityDelegate() {
        override fun onInitializeAccessibilityNodeInfo(host: View, info: android.view.accessibility.AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(host, info)
            info.className = android.widget.Switch::class.java.name
            info.isCheckable = true
            info.isChecked = on
        }
    }
}

fun Context.glyphSpan(res: Int, size: Int = 14): CharSequence {
    val d: Drawable = getDrawable(res)?.mutate() ?: return ""
    d.setBounds(0, 0, dp(size), dp(size))
    return android.text.SpannableString("\uFFFC").apply {
        setSpan(android.text.style.ImageSpan(d, android.text.style.DynamicDrawableSpan.ALIGN_CENTER), 0, 1, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }
}

fun Context.row(title: String, detail: String, dot: Int?, mark: CharSequence? = null, onClick: (() -> Unit)?): View =
    LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(14), dp(13), dp(14), dp(13))
        background = rounded(K.surface)
        if (dot != null) addView(View(context).apply { background = rounded(dot, 4) }, LinearLayout.LayoutParams(dp(8), dp(8)).apply { rightMargin = dp(12) })
        if (mark != null) addView(label(mark, 15f).apply { setPadding(0, 0, dp(8), 0) })
        addView(label(title, 15f).apply { maxLines = 2 }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        if (detail.isNotEmpty()) addView(label(detail, 12f, K.faint))
        if (onClick != null) { setOnClickListener { onClick() }; pressable() } else alpha = 0.55f
        layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(6) }
    }

fun stateLook(state: String?): Pair<Int, String> = when (state) {
    "needsYou" -> K.warn to "needs you"
    "failed" -> K.err to "failed"
    "stuck" -> K.err to "stuck"
    "working" -> K.accent to "working"
    else -> K.faint to "idle"
}

fun rowLook(state: String?): Pair<Int, String> =
    if (state == null || state == "idle") android.graphics.Color.TRANSPARENT to "" else stateLook(state)

fun Context.providerLogo(provider: String?): Int =
    if (provider == "codex") dev.kore.phone.R.drawable.ic_codex else dev.kore.phone.R.drawable.ic_claude

fun Context.providerMark(provider: String?, size: Int = 17): CharSequence {
    val d = getDrawable(providerLogo(provider))?.mutate() ?: return ""
    d.setBounds(0, 0, dp(size), dp(size))
    return android.text.SpannableString("\uFFFC").apply {
        setSpan(android.text.style.ImageSpan(d, android.text.style.DynamicDrawableSpan.ALIGN_CENTER), 0, 1, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }
}

fun fitBars(a: android.app.Activity) {
    val content = a.findViewById<android.view.ViewGroup>(android.R.id.content) ?: return
    a.window.setDecorFitsSystemWindows(false)
    val widest = a.dp(560)
    val kinds = android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.displayCutout() or android.view.WindowInsets.Type.ime()
    content.setOnApplyWindowInsetsListener { v, insets ->
        val bars = insets.getInsets(kinds)
        val side = maxOf(0, (v.width - bars.left - bars.right - widest) / 2)
        v.setPadding(bars.left + side, bars.top, bars.right + side, bars.bottom)
        android.view.WindowInsets.CONSUMED
    }
    content.addOnLayoutChangeListener { v, left, _, right, _, oldLeft, _, oldRight, _ -> if (right - left != oldRight - oldLeft) v.requestApplyInsets() }
}

class RowCache {
    private var kept = HashMap<Any, View>()
    private var used = HashMap<Any, View>()

    fun row(key: Any, make: () -> View): View {
        if (key in used) return make()
        val v = kept.remove(key) ?: make()
        (v.parent as? android.view.ViewGroup)?.removeView(v)
        used[key] = v
        return v
    }

    fun done() {
        kept = used
        used = HashMap()
    }
}
