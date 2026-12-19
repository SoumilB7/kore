package dev.kore.phone.ui

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.view.View
import android.widget.TextView

object Tone {
    const val bg = 0xFF111113.toInt()
    const val l1 = 0xFF171D21.toInt()
    const val l2 = 0xFF1D252A.toInt()
    const val l3 = 0xFF263036.toInt()
    const val hair = 0x14BED7EB
    const val hair2 = 0x21BED7EB
    const val text = 0xFFEDEDED.toInt()
    const val dim = 0xFF89959F.toInt()
    const val faint = 0xFF77828B.toInt()
    const val accent = 0xFF6AB1E7.toInt()
    const val b200 = 0xFFA3C3DC.toInt()
    const val b300 = 0xFF6AB1E7.toInt()
    const val b400 = 0xFF3C97DD.toInt()
    const val b500 = 0xFF257DC1.toInt()
    const val royal = 0xFF4F6BED.toInt()
    const val onAccent = 0xFF0F1418.toInt()
    const val accentFill = 0x216AB1E7
    const val warn = 0xFFE1C08D.toInt()
    const val warnFill = 0x1AE1C08D
    const val warnEdge = 0x24E1C08D
    const val err = 0xFFF0736B.toInt()
    const val errFill = 0x1FF0736B
    const val ok = 0xFF74C991.toInt()
    const val spinClaude = 0xFFF59A55.toInt()
    const val spinCodex = 0xFFFFFFFF.toInt()
    const val codexMark = 0xFFC9CFD4.toInt()
    const val grab = 0xFF3A4148.toInt()
    const val code = 0xFFE8C08A.toInt()
    const val well = 0xFF0D0F11.toInt()
    const val warnCard = 0x2EE1C08D
    const val focus = 0x736AB1E7
    const val l3Pressed = 0xFF2E3A41.toInt()
    const val warnPressed = 0x29E1C08D
    const val held = 0x806AB1E7.toInt()
    const val errPressed = 0x33F0736B
    const val okLine = 0x1A74C991
    const val errLine = 0x1AF0736B
    const val shimmer = 0xFF1B2227.toInt()
    const val knobOn = 0xFFF4F7FA.toInt()
    const val knobOff = 0xFFAEB7BF.toInt()
    const val plan = 0xFF5FB3A8.toInt()
    const val b600 = 0xFF1B6298.toInt()
    const val groupGrey = 0xFF9AA4AD.toInt()
    const val groupBlue = 0xFF6FA8DC.toInt()
    const val groupTeal = 0xFF5FB5AE.toInt()
    const val groupGreen = 0xFF7DBE8B.toInt()
    const val groupSand = 0xFFCDB173.toInt()
    const val groupOrange = 0xFFDE9467.toInt()
    const val groupRose = 0xFFDC7F92.toInt()
    const val groupViolet = 0xFFA390D8.toInt()
}

enum class Type(val sp: Float, val lineSp: Float, val weight: Int, val mono: Boolean = false) {
    Display(24f, 30f, 600),
    Title(18f, 24f, 600),
    Headline(16f, 22f, 600),
    Body(15f, 22f, 400),
    BodyMedium(15f, 20f, 500),
    Callout(13f, 18f, 400),
    Label(12.5f, 16f, 500),
    Caption(12f, 16f, 400),
    Mono(13f, 19f, 400, mono = true),
}

fun TextView.type(role: Type) {
    textSize = role.sp
    lineHeight = (role.lineSp * resources.displayMetrics.scaledDensity).toInt()
    typeface = Typeface.create(if (role.mono) Typeface.MONOSPACE else Typeface.DEFAULT, role.weight, false)
    if (role == Type.Display) letterSpacing = -0.01f
}

object Space {
    const val margin = 16
    const val marginWide = 20
    const val column = 560
    const val rowMin = 60
}

object Radius {
    const val row = 14
    const val group = 16
    const val card = 18
    const val composer = 22
    const val sheet = 28
    const val menu = 16
    const val menuRow = 11
    const val tile = 28
}

object Motion {
    val scale: Float get() = if (ValueAnimator.areAnimatorsEnabled()) 1f else 0f
    fun ms(base: Long): Long = (base * scale).toLong()
    const val press = 120L
    const val sheetIn = 220L
    const val sheetOut = 160L
}

fun Context.shape(fill: Int, radius: Int, edge: Int? = null): GradientDrawable = GradientDrawable().apply {
    setColor(fill)
    cornerRadius = dp(radius).toFloat()
    if (edge != null) setStroke(maxOf(1, dp(1)), edge)
}

fun View.pressFill(fill: Int?, pressedFill: Int, radius: Int, edge: Int? = null) {
    val c = context
    val rest = c.shape(fill ?: 0, radius, edge)
    val pressed = c.shape(pressedFill, radius, edge)
    val states = android.graphics.drawable.StateListDrawable().apply {
        setEnterFadeDuration(Motion.ms(Motion.press).toInt())
        setExitFadeDuration(Motion.ms(Motion.press).toInt())
        addState(intArrayOf(android.R.attr.state_pressed), pressed)
        addState(intArrayOf(), rest)
    }
    background = RippleDrawable(ColorStateList.valueOf(0x1A6AB1E7), states, c.shape(0xFFFFFFFF.toInt(), radius))
    background.jumpToCurrentState()
    isClickable = true
}

class Spinner(context: Context, var tint: Int) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { strokeCap = Paint.Cap.ROUND; style = Paint.Style.STROKE }
    private val point = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Tone.warn }
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    var needsYou = false
        set(v) { if (field != v) { field = v; invalidate() } }
    var ring = Tone.l1
        set(v) { if (field != v) { field = v; invalidate() } }
    private var step = 0
    private val tick = object : Runnable {
        override fun run() {
            step = (step + 1) % 8
            invalidate()
            if (isAttachedToWindow && isShown && Motion.scale > 0f) postDelayed(this, 100)
        }
    }

    override fun onVisibilityAggregated(isVisible: Boolean) {
        super.onVisibilityAggregated(isVisible)
        removeCallbacks(tick)
        if (isVisible && isAttachedToWindow && Motion.scale > 0f) postDelayed(tick, 100)
    }

    init {
        contentDescription = "Working"
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        removeCallbacks(tick)
        if (isShown && Motion.scale > 0f) postDelayed(tick, 100)
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(tick)
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        val unit = minOf(width, height) / 16f
        val cx = width / 2f
        val cy = height / 2f
        paint.strokeWidth = 1.7f * unit
        for (i in 0 until 8) {
            val age = (step - i + 8) % 8
            paint.color = tint
            paint.alpha = ((1f - age * (0.7f / 7f)) * 255).toInt()
            val a = Math.toRadians(i * 45.0 - 90.0)
            val dx = Math.cos(a).toFloat()
            val dy = Math.sin(a).toFloat()
            canvas.drawLine(cx + dx * 2.4f * unit, cy + dy * 2.4f * unit, cx + dx * 5.4f * unit, cy + dy * 5.4f * unit, paint)
        }
        if (needsYou) {
            ringPaint.color = ring
            canvas.drawCircle(cx + 4.8f * unit, cy - 4.8f * unit, 3.2f * unit, ringPaint)
            canvas.drawCircle(cx + 4.8f * unit, cy - 4.8f * unit, 2.2f * unit, point)
        }
    }
}

fun android.app.Activity.sectionLabel(text: String, first: Boolean = false): TextView = TextView(this).apply {
    this.text = text
    type(Type.Label)
    setTextColor(Tone.dim)
    setPadding(dp(4), dp(if (first) 6 else 18), dp(4), dp(8))
}

fun android.app.Activity.grouped(rows: List<View>, inset: Int = 52): android.widget.LinearLayout = android.widget.LinearLayout(this).apply {
    orientation = android.widget.LinearLayout.VERTICAL
    background = shape(Tone.l1, Radius.group, Tone.hair)
    clipToOutline = true
    rows.forEachIndexed { i, row ->
        (row.parent as? android.view.ViewGroup)?.removeView(row)
        if (i > 0) addView(View(context).apply { setBackgroundColor(Tone.hair) },
            android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.MATCH_PARENT, 1).apply { marginStart = dp(inset) })
        addView(row, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.MATCH_PARENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT))
    }
}

fun android.app.Activity.groupRow(
    icon: Int?, title: String, second: String?, titleColor: Int = Tone.text, secondColor: Int = Tone.dim,
    iconTint: Int = Tone.dim, end: View? = null, chevron: Boolean = false, titleMark: Int? = null, go: (() -> Unit)? = null,
): android.widget.LinearLayout = android.widget.LinearLayout(this).apply {
    gravity = android.view.Gravity.CENTER_VERTICAL
    minimumHeight = dp(Space.rowMin)
    setPadding(dp(16), dp(12), dp(16), dp(12))
    if (icon != null) addView(android.widget.ImageView(context).apply {
        setImageResource(icon)
        imageTintList = ColorStateList.valueOf(iconTint)
    }, android.widget.LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginStart = dp(3); marginEnd = dp(3 + 14) })
    addView(android.widget.LinearLayout(context).apply {
        orientation = android.widget.LinearLayout.VERTICAL
        val name = TextView(context).apply { text = title; type(Type.BodyMedium); setTextColor(titleColor) }
        if (titleMark == null) addView(name) else addView(android.widget.LinearLayout(context).apply {
            gravity = android.view.Gravity.CENTER_VERTICAL
            addView(name)
            addView(point(titleMark, 6), android.widget.LinearLayout.LayoutParams(dp(6), dp(6)).apply { marginStart = dp(8) })
        })
        if (second != null) addView(TextView(context).apply { text = second; type(Type.Callout); setTextColor(secondColor) })
    }, android.widget.LinearLayout.LayoutParams(0, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
    if (end != null) {
        val own = end.layoutParams
        val w = own?.width ?: android.widget.LinearLayout.LayoutParams.WRAP_CONTENT
        val h = own?.height ?: android.widget.LinearLayout.LayoutParams.WRAP_CONTENT
        addView(end, android.widget.LinearLayout.LayoutParams(w, h).apply { marginStart = dp(12) })
    }
    if (chevron) addView(android.widget.ImageView(context).apply {
        setImageResource(dev.kore.phone.R.drawable.i_chevron)
        imageTintList = ColorStateList.valueOf(Tone.faint)
    }, android.widget.LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginStart = dp(8) })
    if (go != null) {
        setOnClickListener { go() }
        pressFill(null, Tone.l2, 0)
    }
}

fun android.content.Context.point(color: Int, size: Int = 7): View = View(this).apply {
    background = shape(color, size)
    layoutParams = android.widget.LinearLayout.LayoutParams(dp(size), dp(size))
}

fun android.app.Activity.stateTile(icon: Int, waiting: Boolean, size: Int = 88, radius: Int = Radius.tile, glyph: Int = 32, tint: Boolean = true): View =
    android.widget.FrameLayout(this).apply {
        if (waiting) {
            val ring = View(context).apply {
                background = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    cornerRadius = dp(radius + 8).toFloat()
                    setStroke((1.5f * resources.displayMetrics.density).toInt(), 0x596AB1E7)
                }
            }
            if (Motion.scale > 0f) {
                val breathe = ValueAnimator.ofFloat(0f, 1f).apply {
                    duration = 2400
                    repeatMode = ValueAnimator.REVERSE
                    repeatCount = ValueAnimator.INFINITE
                    addUpdateListener { a ->
                        val t = a.animatedValue as Float
                        ring.alpha = 0.25f + 0.75f * t
                        ring.scaleX = 0.97f + 0.03f * t
                        ring.scaleY = ring.scaleX
                    }
                }
                ring.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                    override fun onViewAttachedToWindow(v: View) = breathe.start()
                    override fun onViewDetachedFromWindow(v: View) = breathe.cancel()
                })
            }
            addView(ring, android.widget.FrameLayout.LayoutParams(dp(size + 16), dp(size + 16), android.view.Gravity.CENTER))
        }
        addView(android.widget.FrameLayout(context).apply {
            background = shape(Tone.l1, radius, Tone.hair2)
            addView(android.widget.ImageView(context).apply {
                setImageResource(icon)
                if (tint) imageTintList = ColorStateList.valueOf(Tone.b200)
            }, android.widget.FrameLayout.LayoutParams(dp(glyph), dp(glyph), android.view.Gravity.CENTER))
        }, android.widget.FrameLayout.LayoutParams(dp(size), dp(size), android.view.Gravity.CENTER))
    }

fun android.app.Activity.emptyState(
    icon: Int, title: String, line: String, button: Pair<String, () -> Unit>? = null, waiting: Boolean = false,
): View = android.widget.LinearLayout(this).apply {
    orientation = android.widget.LinearLayout.VERTICAL
    gravity = android.view.Gravity.CENTER_HORIZONTAL
    setPadding(dp(40), dp(72), dp(40), dp(32))
    addView(stateTile(icon, waiting), android.widget.LinearLayout.LayoutParams(dp(104), dp(104)))
    addView(TextView(context).apply {
        text = title; type(Type.Display); setTextColor(Tone.text); gravity = android.view.Gravity.CENTER
    }, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8) })
    addView(TextView(context).apply {
        text = line; type(Type.Callout); setTextColor(Tone.dim); gravity = android.view.Gravity.CENTER
        maxWidth = dp(250)
    }, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
    if (button != null) addView(TextView(context).apply {
        text = button.first
        type(Type.Body)
        typeface = Typeface.create(Typeface.DEFAULT, 600, false)
        setTextColor(Tone.onAccent)
        gravity = android.view.Gravity.CENTER
        minHeight = dp(46)
        setPadding(dp(24), 0, dp(24), 0)
        maxWidth = dp(260)
        setOnClickListener { button.second() }
        pressFill(Tone.accent, Tone.b400, Radius.row)
    }, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(24) })
}

enum class Btn { Primary, Secondary, Destructive, Quiet }

fun Context.button(text: String, role: Btn, go: () -> Unit): TextView = TextView(this).apply {
    this.text = text
    type(Type.Body)
    typeface = Typeface.create(Typeface.DEFAULT, 600, false)
    gravity = android.view.Gravity.CENTER
    minHeight = dp(46)
    setPadding(dp(16), 0, dp(16), 0)
    contentDescription = text
    setOnClickListener { go() }
    when (role) {
        Btn.Primary -> { setTextColor(Tone.onAccent); pressFill(Tone.accent, Tone.b400, Radius.row) }
        Btn.Secondary -> { setTextColor(Tone.text); pressFill(Tone.l3, Tone.l3Pressed, Radius.row) }
        Btn.Destructive -> { setTextColor(Tone.err); pressFill(Tone.errFill, Tone.errPressed, Radius.row) }
        Btn.Quiet -> { setTextColor(Tone.dim); pressFill(null, Tone.l2, Radius.row) }
    }
}

fun Context.corners(fill: Int, tl: Int, tr: Int, br: Int, bl: Int, edge: Int? = null): GradientDrawable = GradientDrawable().apply {
    setColor(fill)
    val r = floatArrayOf(dp(tl).toFloat(), dp(tl).toFloat(), dp(tr).toFloat(), dp(tr).toFloat(), dp(br).toFloat(), dp(br).toFloat(), dp(bl).toFloat(), dp(bl).toFloat())
    cornerRadii = r
    if (edge != null) setStroke(maxOf(1, dp(1)), edge)
}

class ComposerGround(private val density: Float) : android.graphics.drawable.Drawable() {
    var focused = false
        set(value) { if (field != value) { field = value; invalidateSelf() } }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Tone.l1; setShadowLayer(12f * density, 0f, -8f * density, 0x40000000) }
    private val edge = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = maxOf(1f, density) }
    private val rect = android.graphics.RectF()

    override fun draw(c: Canvas) {
        val r = Radius.composer * density
        val half = edge.strokeWidth / 2
        rect.set(bounds.left + half, bounds.top + half, bounds.right - half, bounds.bottom - half)
        c.drawRoundRect(rect, r, r, fill)
        edge.color = if (focused) Tone.focus else Tone.hair2
        c.drawRoundRect(rect, r, r, edge)
    }

    override fun setAlpha(alpha: Int) = Unit
    override fun setColorFilter(cf: android.graphics.ColorFilter?) = Unit
    @Deprecated("Drawable API") override fun getOpacity() = android.graphics.PixelFormat.TRANSLUCENT
}

object ComposerFit {
    enum class Step {
         Full,
         ShortModel,
         NoModel,
         DotOnly,
    }

    fun step(room: Int, pill: Int, modelFull: Int, modelShort: Int): Step = when {
        pill + modelFull <= room -> Step.Full
        pill + modelShort <= room -> Step.ShortModel
        pill <= room -> Step.NoModel
        else -> Step.DotOnly
    }
}

class SkeletonRow(context: Context) : View(context) {
    private val ground = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Tone.l1 }
    private val band = Paint(Paint.ANTI_ALIAS_FLAG)
    private val rect = android.graphics.RectF()
    private val clip = android.graphics.Path()
    private var t = 0f
    private val run = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 1400
        repeatCount = ValueAnimator.INFINITE
        addUpdateListener { t = it.animatedValue as Float; invalidate() }
    }

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        if (Motion.scale > 0f) run.start()
    }

    override fun onDetachedFromWindow() {
        run.cancel()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        val r = Radius.row * resources.displayMetrics.density
        rect.set(0f, 0f, width.toFloat(), height.toFloat())
        canvas.drawRoundRect(rect, r, r, ground)
        if (Motion.scale == 0f) return
        clip.reset(); clip.addRoundRect(rect, r, r, android.graphics.Path.Direction.CW)
        canvas.save(); canvas.clipPath(clip)
        val w = width * 0.4f
        val x = -w + (width + w) * t
        band.shader = android.graphics.LinearGradient(x, 0f, x + w, 0f, intArrayOf(Tone.l1, Tone.shimmer, Tone.l1), null, android.graphics.Shader.TileMode.CLAMP)
        canvas.drawRect(x, 0f, x + w, height.toFloat(), band)
        canvas.restore()
    }
}

fun android.app.Activity.skeleton(rows: Int = 5): View = android.widget.LinearLayout(this).apply {
    orientation = android.widget.LinearLayout.VERTICAL
    contentDescription = "Loading"
    repeat(rows) { addView(SkeletonRow(context), android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.MATCH_PARENT, dp(64)).apply { if (it > 0) topMargin = dp(8) }) }
}

class MaxWidth(context: Context, private val max: Int) : android.widget.FrameLayout(context) {
    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        getChildAt(0)?.let { child ->
            val lp = child.layoutParams as LayoutParams
            lp.gravity = android.view.Gravity.CENTER_HORIZONTAL or android.view.Gravity.BOTTOM
            lp.width = if (width > max) max else LayoutParams.MATCH_PARENT
        }
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
    }
}
