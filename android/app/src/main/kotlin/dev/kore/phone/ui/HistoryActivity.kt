package dev.kore.phone.ui

import android.content.Intent
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import dev.kore.link.node.Control
import dev.kore.phone.kore
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

class HistoryActivity : NodeActivity() {
    private val windowId by lazy { intent.getStringExtra("window") ?: "" }
    private val rows = ArrayList<JsonObject>()
    private var more = false
    private var archived = false
    private var query = ""
    private var reading: Job? = null
    private var started = false
    private var needs = emptyMap<String, String>()
    private var tints = emptyMap<String, Int>()
    private lateinit var list: LinearLayout
    private lateinit var archiveButton: android.view.View
    private lateinit var state: LinearLayout

    override fun body(): View {
        archiveButton = barButton(barTitle, "▣", "Archived") { archived = !archived; load(reset = true) }
        val search = EditText(this).apply {
            hint = "Search"
            type(Type.Body)
            setHintTextColor(Tone.faint)
            setTextColor(Tone.text)
            background = shape(Tone.l1, 22, Tone.hair)
            minHeight = dp(44)
            setPadding(dp(14), 0, dp(14), 0)
            setCompoundDrawablesRelativeWithIntrinsicBounds(getDrawable(dev.kore.phone.R.drawable.i_search)?.mutate()?.apply {
                setTint(Tone.faint); setBounds(0, 0, dp(18), dp(18))
            }, null, null, null)
            compoundDrawablePadding = dp(10)
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT
            imeOptions = EditorInfo.IME_ACTION_SEARCH
            importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
            contentDescription = "Search chats"
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) = Unit
                override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) = Unit
                override fun afterTextChanged(s: Editable?) { query = s.toString().trim(); load(reset = true, wait = 400) }
            })
        }
        list = column()
        state = column()
        content.addView(search, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(44)).apply { bottomMargin = dp(4) })
        content.addView(list)
        content.addView(state)
        return object : ScrollView(this) {
            override fun onScrollChanged(l: Int, t: Int, oldl: Int, oldt: Int) {
                super.onScrollChanged(l, t, oldl, oldt)
                if (more && reading?.isActive != true && t + height >= content.height - dp(200)) load(reset = false)
            }
        }.apply { addView(content) }
    }

    override fun render(snapshot: JsonObject?) {
        barTitle.text = if (archived) "Archived" else "History"
        if (!started && snapshot != null) { started = true; load(reset = true) }
        val now = DeviceList.needsByKey(snapshot)
        if (now != needs) {
            needs = now
            tints = snapshot?.objs("chats").orEmpty().flatMap { c -> DeviceList.chatKeys(c).filter { it in now }.map { it to workTint(c.str("provider"), c.str("arsenal")) } }.toMap()
            if (rows.isNotEmpty()) draw()
        }
    }

    private fun load(reset: Boolean, wait: Long = 0) {
        val l = link ?: return
        reading?.cancel()
        barTitle.text = if (archived) "Archived" else "History"
        (archiveButton as android.widget.ImageView).imageTintList = android.content.res.ColorStateList.valueOf(if (archived) Tone.accent else Tone.dim)
        val offset = if (reset) 0 else rows.size
        reading = kore.scope.launch {
            if (wait > 0) delay(wait)
            val r = l.read(Control.historyList(windowId, query, archived, offset))
            runOnUiThread {
                if (r == null || r.str("t") == "result") {
                    state.removeAllViews()
                    state.addView(emptyState(dev.kore.phone.R.drawable.i_wifi_off, if (r == null) "$macName didn't answer" else "History isn't open", if (r == null) "Try again in a moment." else refusalWords(r.str("code"), r.str("message"))))
                    return@runOnUiThread
                }
                if (reset) rows.clear()
                rows += r.objs("sessions")
                more = r.bool("more")
                draw()
            }
        }
    }

    private fun draw() {
        list.removeAllViews()
        state.removeAllViews()
        val now = System.currentTimeMillis()
        val buckets = LinkedHashMap<String, MutableList<JsonObject>>()
        for (s in rows) {
            val at = (s["updatedAt"] as? JsonPrimitive)?.longOrNull ?: 0L
            buckets.getOrPut(ControlModel.bucket(at, now)) { ArrayList() } += s
        }
        var first = true
        for ((bucket, sessions) in buckets) {
            list.addView(sectionLabel(bucket, first))
            first = false
            list.addView(grouped(sessions.map { s ->
                val at = (s["updatedAt"] as? JsonPrimitive)?.longOrNull ?: 0L
                historyRow(s, whenText(at, now, bucket)).apply { setOnLongClickListener { menu(it, s); true } }
            }, inset = 47))
        }
        when {
            rows.isNotEmpty() -> Unit
            query.isNotEmpty() -> state.addView(emptyState(dev.kore.phone.R.drawable.i_search, "No chats match", "Search looks at titles."))
            archived -> state.addView(emptyState(dev.kore.phone.R.drawable.i_archive, "No archived chats", "Chats you archive here or on $macName show up here."))
            else -> state.addView(emptyState(dev.kore.phone.R.drawable.i_archive, "No past chats here", "Chats you close in this folder show up here."))
        }
    }

    private fun historyRow(s: JsonObject, time: String): View = LinearLayout(this).apply {
        gravity = android.view.Gravity.CENTER_VERTICAL
        minimumHeight = dp(52)
        setPadding(dp(16), dp(10), dp(16), dp(10))
        val keys = DeviceList.historyKeys(s)
        val waits = keys.firstNotNullOfOrNull { needs[it] }
        addView(if (waits != null) Spinner(context, keys.firstNotNullOfOrNull { tints[it] } ?: workTint(s.str("provider"), null)).apply { needsYou = true; contentDescription = null }
            else android.widget.ImageView(context).apply { setImageResource(providerLogo(s.str("provider"))) },
            LinearLayout.LayoutParams(dp(17), dp(17)).apply { marginEnd = dp(14) })
        val title = s.str("title")?.ifBlank { null } ?: "Untitled chat"
        addView(column().apply {
            addView(label(title).apply { type(if (waits != null) Type.BodyMedium else Type.Body); setTextColor(Tone.text); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END })
            if (waits != null) addView(label(waits).apply { type(Type.Callout); setTextColor(Tone.dim); maxLines = 1; setPadding(0, dp(2), 0, 0) })
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val pinned = kore.pins.pinned(host, DeviceList.historyPinKeys(s))
        if (pinned) addView(android.widget.ImageView(context).apply {
            setImageResource(dev.kore.phone.R.drawable.i_pin); imageTintList = android.content.res.ColorStateList.valueOf(Tone.faint)
        }, LinearLayout.LayoutParams(dp(12), dp(12)).apply { marginStart = dp(8) })
        if (s.bool("archived")) addView(android.widget.ImageView(context).apply {
            setImageResource(dev.kore.phone.R.drawable.i_archive); imageTintList = android.content.res.ColorStateList.valueOf(Tone.faint)
        }, LinearLayout.LayoutParams(dp(15), dp(15)).apply { marginStart = dp(8) })
        addView(label(time).apply { type(Type.Caption); setTextColor(Tone.faint); setPadding(dp(10), 0, 0, 0) })
        contentDescription = listOfNotNull(title, if (pinned) "pinned" else null, if (s.bool("archived")) "archived" else null, time, waits).joinToString(", ")
        setOnClickListener { open(s) }
        pressFill(null, Tone.l2, 0)
    }

    private fun whenText(at: Long, now: Long, bucket: String): String {
        val d = java.util.Date(at)
        return when (bucket) {
            "Today" -> android.text.format.DateFormat.getTimeFormat(this).format(d)
            "This week" -> java.text.SimpleDateFormat("EEE", java.util.Locale.getDefault()).format(d)
            else -> android.text.format.DateFormat.getMediumDateFormat(this).format(d)
        }
    }

    private fun open(s: JsonObject) {
        val id = s.str("id") ?: return
        act(Control.historyOpen(windowId, id)) { r ->
            r.str("chatId")?.let { startActivity(Intent(this, ChatActivity::class.java).putExtra("chat", it)) }
                ?: Quiet.say(this, "Opened on $macName")
        }
    }

    private fun menu(anchor: View, s: JsonObject) {
        val id = s.str("id") ?: return
        val isArchived = s.bool("archived")
        val keys = DeviceList.historyPinKeys(s)
        val device = host
        PopMenu(this).show(anchor, listOfNotNull(
            PopMenu.Item("Open here") { open(s) },
            device?.let { d -> PopMenu.Item(kore.pins.word(d, keys)) { kore.pins.set(d, keys, !kore.pins.pinned(d, keys)); draw() } },
            device?.takeIf { copyOffered(link) }?.let { d ->
                PopMenu.Item("Copy") { copyChat(ChatCopy.Clip(d, macName, windowId, null, id, s.str("provider") ?: "claude", s.str("title")?.ifBlank { null } ?: "Untitled chat")) }
            },
            PopMenu.Item("Rename…") { renameSheet(s.str("title").orEmpty()) { t -> act(Control.historyRename(windowId, id, t)) { load(reset = true) } } },
            PopMenu.Item(if (isArchived) "Unarchive" else "Archive") { act(Control.historyArchive(windowId, id, !isArchived)) { load(reset = true) } },
        ))
    }
}
