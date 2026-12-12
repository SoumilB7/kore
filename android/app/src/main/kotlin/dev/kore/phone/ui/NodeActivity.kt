package dev.kore.phone.ui

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import dev.kore.link.node.NodeClient
import dev.kore.link.node.NodeMachine
import dev.kore.link.node.NodeMachine.State
import dev.kore.phone.kore
import dev.kore.phone.nodeId
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

abstract class NodeActivity : Activity() {
    protected lateinit var root: LinearLayout
    protected lateinit var content: LinearLayout
    private lateinit var banner: TextView

    protected fun quietBanner() { banner.visibility = android.view.View.GONE }
    private lateinit var titleColumn: LinearLayout
    protected lateinit var barTitle: TextView
    protected lateinit var barLead: android.widget.FrameLayout
    protected lateinit var barAfter: LinearLayout
    protected lateinit var barDot: android.view.View
    protected open val showsBack = true
    private var watch: Job? = null
    protected val host: String? get() = nodeId
    protected val link: NodeClient? get() = kore.mesh.node(host)
    protected var linkState: State? = null
    protected var macName: String = "your Mac"

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        macName = link?.name ?: macName
        root = column()
        root.addView(topBar())
        content = column(16)
        root.addView(body(), LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
        setContentView(root)
    }

    private fun topBar(): android.view.View = LinearLayout(this).apply {
        tag = BAR_ROW
        orientation = LinearLayout.HORIZONTAL
        gravity = android.view.Gravity.CENTER_VERTICAL
        setPadding(dp(4), dp(4), if (showsGear) dp(4) else dp(16), dp(4))
        minimumHeight = dp(56)
        if (showsBack) addView(barIcon(dev.kore.phone.R.drawable.i_back, "Back").apply {
            imageTintList = android.content.res.ColorStateList.valueOf(Tone.text)
            setOnClickListener { finish() }
            pressFill(null, Tone.l2, 24)
        }, LinearLayout.LayoutParams(dp(48), dp(48))) else addView(android.view.View(this@NodeActivity), LinearLayout.LayoutParams(dp(12), 1))
        barLead = android.widget.FrameLayout(this@NodeActivity).apply { visibility = android.view.View.GONE }
        addView(barLead, LinearLayout.LayoutParams(dp(17), dp(17)).apply { marginStart = dp(2); marginEnd = dp(8) })
        barTitle = label("").apply { type(Type.Title); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END }
        banner = label("").apply {
            type(Type.Caption)
            setTextColor(Tone.warn)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            visibility = android.view.View.GONE
        }
        barAfter = waitingSymbols().apply { visibility = android.view.View.GONE }
        titleColumn = LinearLayout(this@NodeActivity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = android.view.Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
            addView(LinearLayout(this@NodeActivity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = android.view.Gravity.CENTER_VERTICAL
                addView(barTitle, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
                addView(barAfter, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { marginStart = dp(8) })
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))
            addView(banner)
        }
        addView(titleColumn, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        barDot = android.view.View(this@NodeActivity).apply { visibility = android.view.View.GONE }
        addView(barDot, LinearLayout.LayoutParams(dp(8), dp(8)).apply { marginStart = dp(10) })
        if (showsGear) addView(barIcon(dev.kore.phone.R.drawable.i_gear, "Settings").apply {
            setOnClickListener { startActivity(Intent(this@NodeActivity, SettingsActivity::class.java)) }
            pressFill(null, Tone.l2, 24)
        }, LinearLayout.LayoutParams(dp(48), dp(48)))
    }

    protected open val showsGear = false

    protected open fun body(): android.view.View = ScrollView(this).apply { addView(content) }

    override fun onStart() {
        super.onStart()
        bind()
    }

    protected fun rebind() {
        watch?.cancel()
        linkState = null
        bind()
    }

    private fun bind() {
        val link = link ?: return backHome()
        watch = kore.scope.launch {
            var shown: State? = null
            link.state.combine(link.snapshot) { s, snap -> shownState(s, kore.mesh.networkOn) to snap }.collectLatest { (s, snap) ->
                if (s == State.Connecting && shown != State.Connecting) {
                    runOnUiThread { render(snap) }
                    delay(RECONNECTING_AFTER_MS)
                }
                shown = s
                runOnUiThread {
                    showBanner(link, s)
                    linkState = s
                    render(snap)
                }
            }
        }
    }

    override fun onStop() {
        watch?.cancel()
        super.onStop()
    }

    private fun showBanner(link: NodeClient, s: State) {
        val name = link.name
        val mac = kore.mesh.macFor(link)
        val trouble = troubleWords(s, link.device.value.kind == dev.kore.link.trust.NodeKind.MAC, name, mac)
        val (text, color) = trouble?.let { it.pill to stateWords(s, mac).second } ?: stateWords(s, mac)
        banner.text = text
        banner.setTextColor(color)
        val action = trouble?.action
        titleColumn.setOnClickListener(action?.let { a -> android.view.View.OnClickListener { rowAction(link, a) } })
        titleColumn.isClickable = action != null
        banner.contentDescription = "$name: ${text.removePrefix("● ")}"
        banner.visibility = if (text.isEmpty()) android.view.View.GONE else android.view.View.VISIBLE
        macName = name
    }

    private fun backHome() {
        startActivity(Intent(this, HomeActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        finish()
    }

    override fun startActivity(intent: Intent, options: Bundle?) {
        if (intent.component?.packageName == packageName && !intent.hasExtra("node")) host?.let { intent.putExtra("node", it) }
        super.startActivity(intent, options)
    }

    abstract fun render(snapshot: JsonObject?)

    companion object {
        const val RECONNECTING_AFTER_MS = 1_500L
    }
}

fun shownState(s: State, networkOn: Boolean): State = if (s == State.Idle && networkOn) State.Connecting else s

fun stateWords(s: State, mac: String = "your Mac"): Pair<String, Int> = when (s) {
    State.Up -> "" to K.ok
    State.Connecting -> "● Reconnecting" to K.warn
    State.AwaitingAllow -> "● Waiting for Allow" to K.dim
    is State.Away -> when (s.why) {
        NodeMachine.AwayWhy.ASLEEP -> "● Asleep" to K.dim
        NodeMachine.AwayWhy.OFFLINE -> "● Offline" to K.dim
        NodeMachine.AwayWhy.OFF -> "● Taken offline" to K.dim
        NodeMachine.AwayWhy.UNREACHABLE -> "● Not answering" to K.warn
        NodeMachine.AwayWhy.WAITING -> "● Waiting for $mac" to K.dim
        NodeMachine.AwayWhy.NET_OFF -> "● KoreNet is off" to K.dim
        NodeMachine.AwayWhy.UNREADABLE -> "● Can't read its device list" to K.warn
    }
    is State.Denied -> (if (s.reason == "key-changed") "● Key changed · Pair again" else "● Not allowed") to K.err
    State.Removed -> "● Removed" to K.err
    State.SignedOut -> "● Signed out" to K.warn
    State.Idle -> "● Off" to K.dim
}

fun awayFact(why: NodeMachine.AwayWhy, name: String, mac: String, lastSeen: Long?, now: Long = System.currentTimeMillis()): String {
    val seen = lastSeenWords(lastSeen, now)
    return when (why) {
        NodeMachine.AwayWhy.ASLEEP -> listOfNotNull("asleep", seen).joinToString(" · ")
        NodeMachine.AwayWhy.OFFLINE -> listOfNotNull("offline", seen).joinToString(" · ")
        NodeMachine.AwayWhy.UNREACHABLE -> "not answering"
        NodeMachine.AwayWhy.OFF -> "taken offline on $mac"
        NodeMachine.AwayWhy.WAITING -> "waiting for $mac"
        NodeMachine.AwayWhy.NET_OFF -> "KoreNet is off on $name"
        NodeMachine.AwayWhy.UNREADABLE -> "can't read its device list"
    }
}

fun awayLine(why: NodeMachine.AwayWhy, name: String, mac: String, lastSeen: Long?, now: Long = System.currentTimeMillis()): Pair<String, Boolean> {
    val seen = lastSeenWords(lastSeen, now)
    return when (why) {
        NodeMachine.AwayWhy.ASLEEP -> listOfNotNull("$name is asleep", seen).joinToString(" · ") to true
        NodeMachine.AwayWhy.OFFLINE -> listOfNotNull("$name is offline", seen).joinToString(" · ") to true
        NodeMachine.AwayWhy.UNREACHABLE -> "$name isn't answering" to true
        NodeMachine.AwayWhy.OFF -> "$mac took this phone offline · Bring it online in Devices there" to false
        NodeMachine.AwayWhy.WAITING -> "Waiting for $mac" to true
        NodeMachine.AwayWhy.NET_OFF -> "KoreNet is off on $name" to true
        NodeMachine.AwayWhy.UNREADABLE -> "$name can't read its device list" to true
    }
}

fun keyChangedLine(name: String, at: Long?, now: Long = System.currentTimeMillis(), zone: java.time.ZoneId = java.time.ZoneId.systemDefault()): String? {
    if (at == null || now - at > 24 * 3600_000L || at > now + 60_000L) return null
    val time = java.time.Instant.ofEpochMilli(at).atZone(zone).toLocalTime()
    return "$name's key changed at ${"%02d:%02d".format(time.hour, time.minute)}. If this wasn't you, remove it."
}

fun staleLine(name: String, mac: String): String = "$name hasn't heard from $mac for 3 days · read only"

fun readOnly(welcome: JsonObject?): Boolean = "stale" in Offers.caps(welcome)

enum class RowAction {
    JOIN_AGAIN,
    ASK_AGAIN,
    TRY_AGAIN,
}

data class Trouble(val fact: String, val pill: String, val action: RowAction?)

fun troubleWords(s: State, isMac: Boolean, name: String, mac: String): Trouble? = when {
    s == State.Removed -> Trouble("Removed on ${if (isMac) name else mac} · Join again", "● Removed · Join again", RowAction.JOIN_AGAIN)
    s !is State.Denied -> null
    !isMac -> Trouble("waiting for $mac", "● Waiting for $mac", null)
    (s as State.Denied).reason == "key-changed" -> Trouble("This Mac's key changed: pair again", "● Key changed · Pair again", RowAction.JOIN_AGAIN)
    else -> Trouble("Not allowed · Ask again", "● Not allowed · Ask again", RowAction.ASK_AGAIN)
}

fun Activity.rowAction(node: NodeClient, action: RowAction) {
    when (action) {
        RowAction.JOIN_AGAIN, RowAction.ASK_AGAIN -> startActivity(Intent(this, JoinActivity::class.java).putExtra(JoinActivity.AGAIN, true))
        RowAction.TRY_AGAIN -> node.post(NodeMachine.Event.Trigger)
    }
}

fun nodeLook(s: State): Pair<String, Int> = when (s) {
    State.Up -> "●" to K.ok
    State.Connecting, State.AwaitingAllow -> "◌" to K.warn
    is State.Denied, State.Removed -> "○" to K.err
    else -> "○" to K.faint
}

fun lastSeenWords(at: Long?, now: Long = System.currentTimeMillis()): String? {
    at ?: return null
    val m = (now - at) / 60_000
    return "last seen " + when {
        m < 1 -> "just now"
        m < 60 -> "$m min ago"
        m < 48 * 60 -> "${m / 60} h ago"
        else -> "${m / 1440} days ago"
    }
}
