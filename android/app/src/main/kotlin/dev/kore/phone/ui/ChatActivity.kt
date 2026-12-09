package dev.kore.phone.ui

import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.TextView
import androidx.recyclerview.widget.DiffUtil
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import dev.kore.phone.kore
import dev.kore.phone.link.Transcript
import kotlinx.coroutines.Job
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

class ChatActivity : NodeActivity(), dev.kore.phone.ChatContent {
    private val chatId by lazy { intent.getStringExtra("chat") ?: "" }
    private val transcript by lazy { Transcript(chatId) }
    private lateinit var list: RecyclerView
    private val adapter = Entries()
    private var follow: Job? = null
    private var results: Job? = null
    private lateinit var actions: ChatActions
    private lateinit var opening: LinearLayout
    private lateinit var openingSpinner: Spinner
    private lateinit var leadLogo: android.widget.ImageView
    private lateinit var leadSpin: Spinner
    private lateinit var leadPrompt: PromptMark
    private val ending by lazy { FollowEnd(dp(48)) }
    private var own = false
    private lateinit var jump: TextView
    private var settleQueued = false
    private var laidHeight = 0
    private lateinit var openingText: TextView
    private lateinit var retry: TextView
    private var openTimeout: Job? = null
    private var loaded = false
    private var provider: String? = null
    private var device: String? = null

    private var menuButton: android.view.View? = null
    private var askedEarlier = false

    override fun body(): View = column().apply {
        menuButton = barButton(barTitle, "⋮", "More") { actions.openMenu() }.apply { visibility = View.GONE }
        barButton(barTitle, "＋", "New chat here") { newHere() }
        leadLogo = android.widget.ImageView(this@ChatActivity)
        leadSpin = Spinner(this@ChatActivity, Tone.spinClaude).apply { visibility = View.GONE }
        barLead.addView(leadLogo, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        barLead.addView(leadSpin, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        leadPrompt = PromptMark(this@ChatActivity).apply { visibility = View.GONE }
        barLead.addView(leadPrompt, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        openingSpinner = Spinner(this@ChatActivity, Tone.accent)
        openingText = label("Opening on $macName").apply { type(Type.Callout); setTextColor(Tone.dim); gravity = Gravity.CENTER }
        retry = label("Try again").apply {
            type(Type.Label)
            setTextColor(Tone.accent)
            setPadding(dp(14), dp(8), dp(14), dp(8))
            pressFill(null, Tone.l2, 15)
            visibility = View.GONE
            setOnClickListener { open() }
        }
        opening = LinearLayout(this@ChatActivity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(40), 0, dp(40), 0)
            addView(openingSpinner, LinearLayout.LayoutParams(dp(28), dp(28)))
            addView(openingText.apply { setPadding(0, dp(14), 0, dp(6)) })
            addView(retry)
        }
        list = object : RecyclerView(this@ChatActivity), PickWatch {
            override fun picking(v: TextView, on: Boolean) = this@ChatActivity.picking(v, on)
        }.apply {
            layoutManager = object : LinearLayoutManager(this@ChatActivity) {
                override fun onLayoutCompleted(state: RecyclerView.State?) {
                    super.onLayoutCompleted(state)
                    if (!settleQueued) { settleQueued = true; list.post { settleQueued = false; settle() } }
                }
                override fun onRequestChildFocus(parent: RecyclerView, state: RecyclerView.State, child: View, focused: View?) = true
            }.apply { stackFromEnd = true }
            itemAnimator = null
            adapter = this@ChatActivity.adapter
            val board = intent.getStringArrayExtra("board")
            if (board != null && board.size > 1) {
                val swipe = android.view.GestureDetector(this@ChatActivity, object : android.view.GestureDetector.SimpleOnGestureListener() {
                    override fun onFling(e1: android.view.MotionEvent?, e2: android.view.MotionEvent, vx: Float, vy: Float): Boolean {
                        val dx = e2.x - (e1?.x ?: e2.x)
                        if (kotlin.math.abs(vx) < 900 || kotlin.math.abs(dx) < dp(80) || kotlin.math.abs(vx) < 2 * kotlin.math.abs(vy)) return false
                        val i = board.indexOf(chatId) + if (dx < 0) 1 else -1
                        if (i !in board.indices) return false
                        startActivity(android.content.Intent(this@ChatActivity, ChatActivity::class.java).putExtra("chat", board[i]).putExtra("board", board))
                        @Suppress("DEPRECATION")
                        overridePendingTransition(if (dx < 0) android.R.anim.slide_in_left else android.R.anim.slide_in_left, android.R.anim.fade_out)
                        finish()
                        return true
                    }
                })
                setOnTouchListener { _, ev -> swipe.onTouchEvent(ev); false }
            }
            setPadding(dp(16), dp(8), dp(16), dp(4))
            clipToPadding = false
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrollStateChanged(rv: RecyclerView, state: Int) {
                    if (state == RecyclerView.SCROLL_STATE_DRAGGING) ending.touched()
                    if (state == RecyclerView.SCROLL_STATE_IDLE && ending.holding) {
                        if (ending.released(gapToEnd())) toEndNow(smooth = true)
                        showFollow()
                    }
                }
                override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                    if (dx == 0 && dy == 0) return
                    val holding = ending.holding
                    ending.scrolled(gapToEnd())
                    if (holding) showFollow()
                }
            })
        }
        this@ChatActivity.adapter.registerAdapterDataObserver(object : RecyclerView.AdapterDataObserver() {
            override fun onItemRangeInserted(start: Int, count: Int) = cameAt(start + count - 1)
            override fun onItemRangeChanged(start: Int, count: Int) = cameAt(start + count - 1)
        })
        jump = label("↓  New").apply {
            type(Type.Label)
            setTextColor(Tone.accent)
            setPadding(dp(14), dp(7), dp(14), dp(7))
            pressFill(Tone.l3, Tone.l3Pressed, 16, Tone.hair2)
            elevation = dp(3).toFloat()
            contentDescription = "New, to the end"
            visibility = View.GONE
            setOnClickListener { toEnd(smooth = true) }
        }
        addView(android.widget.FrameLayout(this@ChatActivity).apply {
            addView(list, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(opening, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
            addView(jump, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(10) })
        }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
        clipChildren = false
        actions = ChatActions(this@ChatActivity, chatId) { link }
        actions.sent = { toEnd(smooth = true) }
        addView(actions.view)
    }

    override fun onStart() {
        super.onStart()
        actions.shown()
        val link = link ?: return
        follow = kore.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            link.transcripts.collect { m ->
                if (transcript.apply(m)) {
                    val entries = transcript.entries
                    runOnUiThread {
                        val opened = !loaded
                        if (!loaded) { loaded = true; openTimeout?.cancel(); opening.visibility = View.GONE }
                        val grewAtTop = entries.isNotEmpty() && adapter.firstId != null && entries.first().str("id") != adapter.firstId
                        if (grewAtTop) askedEarlier = false
                        val keep = if (grewAtTop && !ending.following) shownTop() else null
                        adapter.earlier = transcript.hasEarlier || entries.firstOrNull()?.str("kind") == "divider"
                        adapter.submit(entries)
                        keep?.let { (key, top) -> adapter.positionOf(key).takeIf { it >= 0 }?.let { lm.scrollToPositionWithOffset(it, top - list.paddingTop) } }
                        if (opened) toEnd(smooth = false)
                    }
                }
            }
        }
        results = kore.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            link.results.collect { r ->
                runOnUiThread {
                    if (!loaded && r.str("code") == "gone.chat") couldNotOpen()
                    actions.result(r)
                }
            }
        }
        open()
    }

    private val lm get() = list.layoutManager as LinearLayoutManager

    private fun gapToEnd(): Int {
        val n = adapter.itemCount
        if (n == 0) return 0
        val last = lm.findViewByPosition(n - 1) ?: return Int.MAX_VALUE / 2
        return maxOf(0, lm.getDecoratedBottom(last) - (list.height - list.paddingBottom))
    }

    private fun settle() {
        val resized = list.height != laidHeight
        laidHeight = list.height
        if (ending.laidOut(gapToEnd(), resized)) toEndNow(smooth = !resized)
        showFollow()
    }

    private fun toEnd(smooth: Boolean) {
        ending.toEnd()
        showFollow()
        toEndNow(smooth)
    }

    private fun toEndNow(smooth: Boolean) {
        val n = adapter.itemCount
        if (n == 0) return
        val gap = gapToEnd()
        when {
            gap <= 0 -> Unit
            lm.findViewByPosition(n - 1) == null -> list.scrollToPosition(n - 1)
            smooth && Motion.scale > 0f && gap <= 2 * list.height -> list.smoothScrollBy(0, gap)
            else -> list.scrollBy(0, gap)
        }
    }

    private fun showFollow() {
        if (lm.stackFromEnd != ending.following && !ending.holding && !list.isComputingLayout) {
            val pin = if (ending.following) null else lm.findFirstVisibleItemPosition().takeIf { it >= 0 }
                ?.let { p -> lm.findViewByPosition(p)?.let { p to lm.getDecoratedTop(it) } }
            lm.stackFromEnd = ending.following
            pin?.let { (p, top) -> lm.scrollToPositionWithOffset(p, top - list.paddingTop) }
        }
        val v = if (ending.jump) View.VISIBLE else View.GONE
        if (jump.visibility != v) jump.visibility = v
    }

    private val picked = HashSet<TextView>()

    private fun picking(v: TextView, on: Boolean) {
        if (on) picked.add(v) else picked.remove(v)
        val now = picked.isNotEmpty()
        if (now == ending.picking) return
        ending.picked(now)
        if (now) {
            if (lm.stackFromEnd) {
                val pin = lm.findFirstVisibleItemPosition().takeIf { it >= 0 }?.let { p -> lm.findViewByPosition(p)?.let { p to lm.getDecoratedTop(it) } }
                lm.stackFromEnd = false
                pin?.let { (p, top) -> lm.scrollToPositionWithOffset(p, top - list.paddingTop) }
            }
            return
        }
        list.post {
            if (ending.picking) return@post
            adapter.release()
            showFollow()
            settle()
        }
    }

    private fun holdsPick(row: View): Boolean = picked.any { v ->
        var at: android.view.ViewParent? = v.parent
        while (at != null && at !== row) at = at.parent
        at === row
    }

    private fun cameAt(last: Int) {
        if (own || ending.following || last <= lm.findLastVisibleItemPosition()) return
        ending.cameBelow()
        showFollow()
    }

    private fun shownTop(): Pair<String, Int>? {
        var p = lm.findFirstVisibleItemPosition()
        if (p < 0) return null
        if (adapter.keyAt(p) == "earlier") p++
        val v = lm.findViewByPosition(p) ?: return null
        return (adapter.keyAt(p) ?: return null) to lm.getDecoratedTop(v)
    }

    private fun open() {
        val link = link ?: return
        if (!loaded) {
            opening.visibility = View.VISIBLE
            openingSpinner.visibility = View.VISIBLE
            openingText.text = "Opening on $macName"
            retry.visibility = View.GONE
            openTimeout?.cancel()
            openTimeout = kore.scope.launch {
                kotlinx.coroutines.delay(10_000)
                runOnUiThread { if (!loaded) couldNotOpen() }
            }
        }
        link.openTranscript(chatId)
    }

    private fun couldNotOpen() {
        openingSpinner.visibility = View.GONE
        openingText.text = "Couldn't open this chat on $macName"
        retry.visibility = View.VISIBLE
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        actions.oriented(newConfig.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE)
    }

    @Deprecated("The platform's activity results")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: android.content.Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        actions.onResult(requestCode, resultCode, data)
    }

    override fun onStop() {
        actions.leave()
        openTimeout?.cancel()
        follow?.cancel()
        results?.cancel()
        link?.closeTranscript(chatId)
        super.onStop()
    }

    override fun render(snapshot: JsonObject?) {
        val chat = snapshot?.chatsById()?.get(chatId)
        chat?.let { kore.seen.opened(chatId, (it["lastAt"] as? kotlinx.serialization.json.JsonPrimitive)?.content?.toLongOrNull()) }
        actions.render(chat, snapshot)
        adapter.queued = (chat?.get("queued") as? kotlinx.serialization.json.JsonPrimitive)?.content?.toIntOrNull() ?: 0
        if (chat != null) adapter.running = chat.bool("running")
        adapter.canFork = chat?.obj("can")?.let { if (it.containsKey("fork")) it.bool("fork") else null }
        adapter.rescue = ControlModel.rescue(chat?.obj("rescue")) { at -> whenText(at) }
        menuButton?.visibility = if (chat != null && (chat.containsKey("controls") || link.hasControl(snapshot))) View.VISIBLE else View.GONE
        val was = provider
        provider = chat?.str("provider") ?: provider
        device = chat?.str("device")
        if (provider != was) adapter.notifyDataSetChanged()
        barTitle.text = chat?.str("title") ?: "Chat"
        val waiting = Waiting.of(chat)
        val working = chat?.bool("running") == true || waiting != null
        val prompt = Waiting.promptOnly(chat)
        barAfter.showWaiting(if (prompt) waiting?.let { w -> Waiting(w.agents, 0).takeIf { it.agents > 0 } } else waiting)
        leadPrompt.visibility = if (prompt) View.VISIBLE else View.GONE
        leadPrompt.needsYou = prompt && chat?.str("state") == "needsYou"
        val arsenal = chat?.str("arsenal")
        provider?.let { leadLogo.setImageResource(providerLogo(it)) }
        leadLogo.imageTintList = logoTint(arsenal)?.let { android.content.res.ColorStateList.valueOf(it) }
        leadSpin.tint = workTint(provider, arsenal)
        leadPrompt.tint = leadSpin.tint
        leadPrompt.ring = Tone.bg
        leadLogo.visibility = if (working || prompt) View.INVISIBLE else View.VISIBLE
        leadSpin.visibility = if (working && !prompt) View.VISIBLE else View.GONE
        barLead.visibility = if (provider != null) View.VISIBLE else View.GONE
    }

    private fun whenText(at: Long): String {
        val time = android.text.format.DateFormat.getTimeFormat(this).format(java.util.Date(at))
        val same = android.text.format.DateUtils.isToday(at)
        return if (same) "at $time" else java.text.SimpleDateFormat("EEE", java.util.Locale.getDefault()).format(java.util.Date(at)) + " " + time
    }

    private fun loadEarlier() {
        val l = link ?: return
        askedEarlier = true
        adapter.notifyItemChanged(0)
        l.post(if (transcript.hasEarlier) dev.kore.link.node.Control.txMore(chatId) else dev.kore.link.node.Control.txEarlier(chatId))
        list.postDelayed({ if (askedEarlier) { askedEarlier = false; adapter.earlier = transcript.hasEarlier; adapter.submit(transcript.entries) } }, 8_000)
    }

    private fun messageMenu(anchor: View, e: JsonObject, table: String? = null) {
        val id = e.str("id") ?: return
        val after = e.str("kind") != "user"
        val text = e.str("text")?.takeIf { it.isNotEmpty() } ?: Doc.render(e.objs("doc")).toString()
        val clip = getSystemService(android.content.ClipboardManager::class.java)
        val items = mutableListOf<PopMenu.Item>()
        if (table != null) items += PopMenu.Item("Copy table") { clip.setPrimaryClip(android.content.ClipData.newPlainText("Table", table)) }
        items += PopMenu.Item("Copy") { clip.setPrimaryClip(android.content.ClipData.newPlainText("Message", text)) }
        adapter.canFork?.let { can -> items += PopMenu.Item(if (after) "Fork after this" else "Fork from here", enabled = can) { actions.fork(id, after) } }
        adapter.canFork?.let { can -> items += PopMenu.Item("Roll back to here", danger = true, enabled = can && !actions.turnRunning) { actions.revert(id, after) } }
        PopMenu(this).show(anchor, items)
    }

    private fun openChanges(e: JsonObject) {
        val changes = e.objs("changes")
        val turn = e.str("turn") ?: return
        fun open(path: String) = startActivity(android.content.Intent(this, DiffActivity::class.java)
            .putExtra("chat", chatId).putExtra("turn", turn).putExtra("path", path))
        if (changes.size == 1) return open(changes[0].str("path") ?: return)
        lateinit var s: Sheet
        s = Sheet(this).show {
            title("Changes")
            for (c in changes) {
                val path = c.str("path") ?: continue
                val counts = android.text.SpannableStringBuilder()
                    .append("+${c["added"].int() ?: 0}", android.text.style.ForegroundColorSpan(K.ok), 0).append(" ")
                    .append("−${c["removed"].int() ?: 0}", android.text.style.ForegroundColorSpan(K.err), 0)
                item(path.substringAfterLast('/'), detail = counts, chevron = true, tag = path) { s.dismiss(); open(path) }
            }
        }
    }

    private sealed class Item {
        data class One(val e: JsonObject) : Item()
        object Earlier : Item()
        data class Rescue(val line: ControlModel.RescueLine) : Item()
        data class Work(val key: String, val steps: List<JsonObject>, val open: Boolean) : Item()
        data class Live(val e: JsonObject) : Item()
        object Pending : Item()
        data class Queued(val count: Int) : Item()
    }

    private inner class Entries : RecyclerView.Adapter<RecyclerView.ViewHolder>() {
        private var entries: List<JsonObject> = emptyList()
        private var items: List<Item> = emptyList()
        private val open = HashSet<String>()
        private val openTools = HashSet<String>()
        private var turned: String? = null
        private val held = HashSet<String>()

        fun release() {
            val keys = held.toList()
            held.clear()
            for (k in keys) positionOf(k).takeIf { it >= 0 }?.let(::notifyItemChanged)
        }
        var queued = 0
            set(value) { if (field != value) { field = value; rebuild() } }
        var running = false
            set(value) { if (field != value) { field = value; rebuild() } }
        var earlier = false
        var canFork: Boolean? = null
        var rescue: List<ControlModel.RescueLine> = emptyList()
            set(value) { if (field != value) { field = value; rebuild() } }
        val firstId: String? get() = entries.firstOrNull()?.str("id")
        fun keyAt(i: Int): String? = items.getOrNull(i)?.let(::keyOf)
        fun positionOf(key: String): Int = items.indexOfFirst { keyOf(it) == key }

        fun submit(list: List<JsonObject>) {
            entries = list
            rebuild()
        }

        private fun rebuild() {
            val out = ArrayList<Item>()
            if (earlier && entries.isNotEmpty()) out.add(Item.Earlier)
            for (f in LiveWork.fold(entries, open, running)) out.add(when (f) {
                is LiveWork.Fold.One -> Item.One(f.e)
                is LiveWork.Fold.Work -> Item.Work(f.key, f.steps, f.open)
                is LiveWork.Fold.Live -> Item.Live(f.e)
                LiveWork.Fold.Pending -> Item.Pending
            })
            if (queued > 0) out.add(Item.Queued(queued))
            rescue.forEach { out.add(Item.Rescue(it)) }
            val old = items
            items = out
            DiffUtil.calculateDiff(object : DiffUtil.Callback() {
                override fun getOldListSize() = old.size
                override fun getNewListSize() = out.size
                override fun areItemsTheSame(o: Int, n: Int) = keyOf(old[o]) == keyOf(out[n])
                override fun areContentsTheSame(o: Int, n: Int) = sameContent(old[o], out[n])
            }, false).dispatchUpdatesTo(this)
        }

        private fun keyOf(item: Item): String = when (item) {
            is Item.One -> "e:" + (item.e.str("id") ?: System.identityHashCode(item.e).toString())
            is Item.Work -> "w:" + item.key
            is Item.Live -> "l:" + (item.e.str("id") ?: System.identityHashCode(item.e).toString())
            Item.Pending -> "pending"
            is Item.Rescue -> "r:" + item.line.key
            Item.Earlier -> "earlier"
            is Item.Queued -> "queued"
        }

        private fun sameContent(a: Item, b: Item): Boolean = when {
            a is Item.One && b is Item.One -> a.e === b.e || a.e == b.e
            a is Item.Work && b is Item.Work -> a.steps.size == b.steps.size && a.open == b.open
            a is Item.Live && b is Item.Live -> a.e === b.e || a.e == b.e
            a is Item.Pending && b is Item.Pending -> true
            a is Item.Rescue && b is Item.Rescue -> a == b
            else -> false
        }

        private fun changed(id: String?) {
            val i = items.indexOfFirst { it is Item.One && it.e.str("id") == id }
            if (i >= 0) notifyItemChanged(i)
        }

        override fun getItemCount() = items.size

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int) = object : RecyclerView.ViewHolder(
            Row(this@ChatActivity).apply {
                layoutParams = RecyclerView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                addView(label("", 15f), android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                addView(View(this@ChatActivity).apply { setBackgroundColor(K.line); visibility = View.GONE },
                    0, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1, Gravity.CENTER_VERTICAL))
                addView(LinearLayout(this@ChatActivity).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE },
                    android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                        topMargin = dp(6); bottomMargin = dp(6)
                    })
                addView(Spinner(this@ChatActivity, Tone.spinClaude).apply { visibility = View.GONE },
                    android.widget.FrameLayout.LayoutParams(dp(13), dp(13), Gravity.START or Gravity.CENTER_VERTICAL).apply { leftMargin = dp(16) })
            },
        ) {}

        override fun onBindViewHolder(holder: RecyclerView.ViewHolder, position: Int) {
            val frame = holder.itemView as Row
            val key = keyOf(items[position])
            if (frame.key == key && holdsPick(frame)) { held.add(key); return }
            frame.key = key
            val rule = frame.getChildAt(0)
            val v = frame.getChildAt(1) as TextView
            val docBox = frame.getChildAt(2) as LinearLayout
            val spin = frame.getChildAt(3) as Spinner
            rule.visibility = View.GONE
            docBox.visibility = View.GONE
            spin.visibility = View.GONE
            v.picks(false)
            frame.menu = null
            v.visibility = View.VISIBLE
            v.maxWidth = Int.MAX_VALUE
            v.background = null
            v.setOnClickListener(null)
            v.setOnTouchListener(null)
            v.setOnLongClickListener(null)
            v.movementMethod = null
            v.isLongClickable = false
            v.gravity = Gravity.START
            v.contentDescription = null
            frame.setOnLongClickListener(null)
            v.setPadding(dp(4), dp(6), dp(4), dp(6))
            v.setTextColor(K.text)
            v.type(Type.Body)
            v.setCompoundDrawablesRelative(null, null, null, null)
            (v.layoutParams as android.widget.FrameLayout.LayoutParams).apply {
                width = ViewGroup.LayoutParams.MATCH_PARENT; gravity = Gravity.START
                topMargin = dp(4); bottomMargin = dp(4); leftMargin = 0; rightMargin = 0
            }
            when (val item = items[position]) {
                is Item.Work -> {
                    val expanded = item.key in open
                    v.text = "Worked · ${item.steps.size} ${if (item.steps.size == 1) "step" else "steps"}"
                    v.setTextColor(Tone.faint)
                    v.type(Type.Callout)
                    v.contentDescription = "Worked, ${item.steps.size} ${if (item.steps.size == 1) "step" else "steps"}, ${if (expanded) "open" else "closed"}"
                    val chevron = android.graphics.drawable.RotateDrawable().apply {
                        drawable = getDrawable(dev.kore.phone.R.drawable.i_chevron)?.mutate()?.apply { setTint(Tone.faint) }
                        fromDegrees = 0f; toDegrees = 90f
                        isPivotXRelative = true; pivotX = 0.5f; isPivotYRelative = true; pivotY = 0.5f
                        setBounds(0, 0, dp(15), dp(15))
                        val to = if (expanded) 10_000 else 0
                        if (turned == item.key && Motion.scale > 0f) {
                            level = 10_000 - to
                            android.animation.ObjectAnimator.ofInt(this, "level", 10_000 - to, to).setDuration(Motion.ms(120)).start()
                        } else level = to
                    }
                    if (turned == item.key) turned = null
                    v.setCompoundDrawablesRelative(chevron, null, null, null)
                    v.compoundDrawablePadding = dp(6)
                    v.setOnClickListener {
                        if (!open.add(item.key)) open.remove(item.key)
                        turned = item.key
                        ending.ownChange()
                        own = true
                        try { rebuild() } finally { own = false }
                    }
                }
                is Item.One -> {
                    val doc = formatted(item.e)
                    if (item.e.str("kind") in setOf("answer", "plan") && doc.isNotEmpty()) {
                        v.visibility = View.GONE
                        docBox.visibility = View.VISIBLE
                        if (docBox.tag != doc) { DocViews.build(this@ChatActivity, doc, docBox); docBox.tag = doc }
                    } else bind(v, item.e)
                    if (item.e.str("kind") == "divider") rule.visibility = View.VISIBLE
                    if (TextPick.selectable(item.e.str("kind"))) {
                        val menu = { at: View -> DocViews.tableText(at).let { messageMenu(if (it != null) at else if (v.visibility == View.VISIBLE) v else docBox, item.e, it) } }
                        frame.menu = menu
                        val hold = View.OnLongClickListener { pressed -> menu(pressed); true }
                        frame.setOnLongClickListener(hold)
                        if (v.visibility == View.VISIBLE) v.picks() else holdAll(docBox, hold)
                    }
                }
                Item.Earlier -> {
                    v.text = if (askedEarlier) "Loading the earlier conversation…" else "Earlier conversation  ⌃"
                    v.setTextColor(K.faint)
                    v.type(Type.Callout)
                    v.gravity = Gravity.CENTER
                    v.contentDescription = "Earlier conversation"
                    if (!askedEarlier) v.setOnClickListener { loadEarlier() }
                    return
                }
                is Item.Live -> bindLive(v, spin, item)
                Item.Pending -> {
                    v.text = "Working…"
                    v.setTextColor(Tone.faint); v.type(Type.Callout)
                    v.maxLines = 1
                    v.setPadding(dp(26), dp(5), dp(4), dp(5))
                    spin.tint = if (provider == "codex") Tone.spinCodex else Tone.spinClaude
                    spin.visibility = View.VISIBLE
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
                }
                is Item.Rescue -> { bindRescue(v, item.line); return }
                is Item.Queued -> {
                    v.text = if (item.count == 1) "⟳ 1 message queued · goes when the turn ends" else "⟳ ${item.count} messages queued · go when the turn ends"
                    v.setTextColor(K.faint)
                    v.type(Type.Callout)
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
                }
            }
        }

        private fun formatted(e: JsonObject): List<JsonObject> {
            val doc = e.objs("doc")
            if (doc.isNotEmpty()) return doc
            val text = e.str("text")?.takeIf { it.isNotEmpty() } ?: return emptyList()
            return Markdown.cache.blocks(e.str("id") ?: return emptyList(), text, streaming = !e.bool("done"))
        }

        private fun bindLive(v: TextView, spin: Spinner, item: Item.Live) {
            val line = LiveWork.line(item.e)
            v.text = if (line.thought) line.what else listOfNotNull(line.what, line.on).joinToString(" · ")
            v.type(Type.Callout)
            v.setTextColor(Tone.faint)
            if (line.thought) v.setTypeface(v.typeface, android.graphics.Typeface.ITALIC)
            v.maxLines = 1
            v.ellipsize = android.text.TextUtils.TruncateAt.END
            v.setPadding(dp(26), dp(5), dp(4), dp(5))
            (v.layoutParams as android.widget.FrameLayout.LayoutParams).apply { leftMargin = dp(10); topMargin = dp(1); bottomMargin = dp(1) }
            v.contentDescription = listOfNotNull("Working", line.what, line.on).joinToString(", ")
            spin.tint = if (provider == "codex") Tone.spinCodex else Tone.spinClaude
            spin.visibility = View.VISIBLE
        }

        private fun holdAll(v: View, hold: View.OnLongClickListener) {
            if (v is TextView && v.isTextSelectable) return
            v.setOnLongClickListener(hold)
            if (v is ViewGroup) for (i in 0 until v.childCount) holdAll(v.getChildAt(i), hold)
        }

        override fun onViewAttachedToWindow(holder: RecyclerView.ViewHolder) = rearm(holder.itemView)

        private fun rearm(v: View) {
            if (v is TextView) { if (v.isTextSelectable && v !in picked) { v.isEnabled = false; v.isEnabled = true } }
            else if (v is ViewGroup) for (i in 0 until v.childCount) rearm(v.getChildAt(i))
        }

        private fun bindRescue(v: TextView, line: ControlModel.RescueLine) {
            v.type(Type.Callout)
            v.setTextColor(K.dim)
            v.gravity = Gravity.START
            v.maxLines = Int.MAX_VALUE
            v.ellipsize = null
            v.text = android.text.SpannableStringBuilder().apply {
                if (line.warn) append("⚠  ", android.text.style.ForegroundColorSpan(K.warn), 0)
                append(line.text)
                for (a in line.actions) {
                    val word = when (a) { "retry", "retryTurn" -> "Retry"; "stop" -> "Stop"; "continue" -> "Continue"; else -> "×" }
                    append("    ")
                    val start = length
                    append(word)
                    setSpan(object : android.text.style.ClickableSpan() {
                        override fun onClick(w: View) = actions.rescue(a, line.key.substringAfter(':', "").ifEmpty { null })
                        override fun updateDrawState(ds: android.text.TextPaint) {
                            ds.color = if (a == "stop" || a == "cancelContinue") K.dim else K.accent
                            ds.isFakeBoldText = a != "cancelContinue"
                        }
                    }, start, length, 0)
                }
            }
            v.movementMethod = android.text.method.LinkMovementMethod.getInstance()
            (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
        }

        private fun bindReports(v: TextView, e: JsonObject, sender: JsonObject) {
            val id = e.str("id") ?: ""
            val whole = id in openTools
            v.text = Senders.reports(sender, device, whole, K.dim, K.faint, K.warn, K.err)
            v.type(Type.Callout)
            v.setTextColor(K.faint)
            v.background = corners(Tone.l2 and 0x00FFFFFF or (0x80 shl 24), 10, 10, 10, 10)
            v.setPadding(dp(10), dp(6), dp(10), dp(6))
            v.maxLines = if (whole) Int.MAX_VALUE else Senders.count(sender)
            v.ellipsize = if (whole) null else android.text.TextUtils.TruncateAt.END
            v.contentDescription = Senders.spoken(sender, device)
            (v.layoutParams as android.widget.FrameLayout.LayoutParams).apply {
                width = ViewGroup.LayoutParams.WRAP_CONTENT; gravity = Gravity.START; leftMargin = dp(10)
            }
            Senders.chips(sender).firstOrNull()?.let { first -> v.setOnClickListener { openSender(first) } }
            v.isLongClickable = true
            v.setOnLongClickListener { if (!openTools.add(id)) openTools.remove(id); changed(id); true }
        }

        private fun openSender(sender: JsonObject) {
            val short = sender.str("short") ?: return
            val id = link?.snapshot?.value?.chatsById()?.keys?.firstOrNull { it.lowercase().startsWith(short) } ?: return
            startActivity(android.content.Intent(this@ChatActivity, ChatActivity::class.java).putExtra("chat", id))
        }

        private fun userText(e: JsonObject): CharSequence {
            val text = e.obj("sender")?.str("shown") ?: e.str("text").orEmpty()
            val files = e.objs("attachments")
            if (files.isEmpty()) return text
            return android.text.SpannableStringBuilder(text).apply {
                for (f in files) {
                    val ref = f.str("ref") ?: continue
                    if (isNotEmpty()) append("\n")
                    val from = length
                    val thumb = Thumbs.get(ref)
                    if (thumb != null) {
                        val w = dp(160)
                        val h = (w.toFloat() * thumb.height / maxOf(1, thumb.width)).toInt()
                        val d = android.graphics.drawable.BitmapDrawable(resources, thumb).apply { setBounds(0, 0, w, h) }
                        append("\uFFFC", android.text.style.ImageSpan(d), 0)
                    } else {
                        append(glyphSpan(dev.kore.phone.R.drawable.ic_attach)).append(" " + (f.str("name") ?: "attachment"))
                        val l = link
                        if (l != null && f.str("kind") == "image") Thumbs.fetch(kore.scope, l, chatId, ref) { runOnUiThread { changed(e.str("id")) } }
                    }
                    if (f.str("kind") == "image") setSpan(ImageRef(ref, f.str("name")), from, length, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
            }
        }

        private fun tapImages(v: TextView) {
            val spanned = v.text as? android.text.Spanned ?: return
            if (spanned.getSpans(0, spanned.length, ImageRef::class.java).isEmpty()) return
            var x = 0f
            var y = 0f
            var down = 0L
            val slop = android.view.ViewConfiguration.get(this@ChatActivity).scaledTouchSlop
            v.setOnTouchListener { _, ev ->
                when (ev.actionMasked) {
                    android.view.MotionEvent.ACTION_DOWN -> { x = ev.x; y = ev.y; down = ev.eventTime }
                    android.view.MotionEvent.ACTION_UP -> if (!v.hasSelection() &&
                        TextPick.isTap(ev.x - x, ev.y - y, ev.eventTime - down, slop, android.view.ViewConfiguration.getLongPressTimeout().toLong())) {
                        val text = v.text as? android.text.Spanned
                        val at = v.getOffsetForPosition(x, y)
                        text?.getSpans(maxOf(0, at - 1), at + 1, ImageRef::class.java)?.firstOrNull()?.let { ImageActivity.open(this@ChatActivity, chatId, it.ref, it.name) }
                    }
                }
                false
            }
        }

        private fun bind(v: TextView, e: JsonObject) {
            val sender = e.obj("sender")
            if (sender != null && sender.str("kind") == "report") { bindReports(v, e, sender); return }
            when (e.str("kind")) {
                "user" -> {
                    v.text = userText(e)
                    tapImages(v)
                    v.background = corners(Tone.l2, 18, 18, 6, 18)
                    v.setPadding(dp(14), dp(9), dp(14), dp(9))
                    if (sender != null) {
                        val tag = Senders.tagHeight(v.paint, v.textSize)
                        v.text = Senders.tagged(userText(e), sender, device, K.faint, dp(4) + dp(9))
                        v.background = android.graphics.drawable.LayerDrawable(arrayOf<android.graphics.drawable.Drawable>(corners(Tone.l2, 18, 18, 6, 18))).apply { setLayerInset(0, 0, tag + dp(4), 0, 0) }
                        v.setPadding(dp(14), 0, dp(14), dp(9))
                        v.contentDescription = "Sent by ${Senders.label(sender, device)}, ${Senders.time(sender)}"
                        v.setOnClickListener { openSender(sender) }
                    }
                    val column = (list.width - list.paddingLeft - list.paddingRight).takeIf { it > 0 } ?: resources.displayMetrics.widthPixels
                    v.maxWidth = (column * 0.82f).toInt()
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).apply {
                        width = ViewGroup.LayoutParams.WRAP_CONTENT; gravity = Gravity.END; topMargin = dp(14); leftMargin = 0
                    }
                }
                "answer", "plan" -> v.text = e.str("text").orEmpty()
                "tool" -> {
                    val tool = e.obj("tool")
                    val id = e.str("id") ?: ""
                    val name = tool?.str("name").orEmpty()
                    val what = tool?.str("summary") ?: tool?.str("path") ?: ""
                    val expanded = id in openTools
                    v.text = android.text.SpannableStringBuilder().apply {
                        append(name, android.text.style.StyleSpan(android.graphics.Typeface.BOLD), 0)
                        if (what.isNotEmpty()) append("  ").append(what, android.text.style.TypefaceSpan("monospace"), 0)
                        e.objs("changes").takeIf { it.isNotEmpty() }?.let { ch ->
                            val add = ch.sumOf { it["added"].int() ?: 0 }
                            val del = ch.sumOf { it["removed"].int() ?: 0 }
                            append("  ").append("+$add", android.text.style.ForegroundColorSpan(K.ok), 0)
                            append(" ").append("−$del", android.text.style.ForegroundColorSpan(K.err), 0)
                        }
                        if (!e.bool("done")) append("  …", android.text.style.ForegroundColorSpan(K.faint), 0)
                        if (expanded) {
                            tool?.str("input")?.takeIf { it.isNotEmpty() && it != what }?.let { input ->
                                append("\n\n").append(input, android.text.style.TypefaceSpan("monospace"), 0)
                            }
                            tool?.str("result")?.takeIf { it.isNotEmpty() }?.let { result ->
                                append("\n\n")
                                val start = length
                                append(result)
                                setSpan(android.text.style.TypefaceSpan("monospace"), start, length, 0)
                                setSpan(android.text.style.ForegroundColorSpan(K.text), start, length, 0)
                            }
                        }
                    }
                    v.maxLines = if (expanded) 40 else 1
                    v.ellipsize = android.text.TextUtils.TruncateAt.END
                    v.setTextColor(if (e.bool("isError")) K.err else K.dim)
                    v.type(Type.Callout)
                    if (expanded) {
                        v.background = shape(Tone.l1, 12, Tone.hair)
                        v.setPadding(dp(10), dp(8), dp(10), dp(8))
                    }
                    if (e.objs("changes").isNotEmpty() && e.str("turn") != null) v.setOnClickListener { openChanges(e) }
                    else v.setOnClickListener { if (!openTools.add(id)) openTools.remove(id); changed(id) }
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
                }
                "summary" -> {
                    val who = if (provider == "codex") "Codex" else "Claude"
                    v.text = android.text.SpannableStringBuilder().apply {
                        append("Summary from $who", android.text.style.ForegroundColorSpan(K.faint), 0)
                        setSpan(android.text.style.RelativeSizeSpan(0.85f), 0, length, 0)
                        append("\n")
                        val start = length
                        append(Doc.render(formatted(e)))
                        setSpan(android.text.style.QuoteSpan(K.line, dp(2), dp(10)), start, length, 0)
                        setSpan(android.text.style.ForegroundColorSpan(K.dim), start, length, 0)
                    }
                    v.textSize = 14f
                }
                "thinking" -> {
                    val id = e.str("id") ?: ""
                    val text = e.str("text")?.takeIf { it.isNotBlank() }
                    val expanded = text != null && id in openTools
                    v.text = when {
                        text == null -> "Thinking…"
                        expanded -> text
                        else -> "Thought · " + text.lineSequence().first { it.isNotBlank() }.trim()
                    }
                    v.setTextColor(K.faint); v.type(Type.Callout)
                    v.setTypeface(v.typeface, android.graphics.Typeface.ITALIC)
                    v.maxLines = if (expanded) Int.MAX_VALUE else 1
                    v.ellipsize = if (expanded) null else android.text.TextUtils.TruncateAt.END
                    v.contentDescription = if (text == null) null else if (expanded) "Thinking, open" else "Thinking, closed"
                    if (text != null) v.setOnClickListener { if (!openTools.add(id)) openTools.remove(id); notifyDataSetChanged() }
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
                }
                "agent" -> {
                    v.text = "Agent · ${e.obj("agent")?.str("name") ?: ""} · ${e.obj("agent")?.str("status") ?: ""}"
                    v.setTextColor(K.dim); v.type(Type.Callout)
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).leftMargin = dp(10)
                }
                "notice" -> {
                    v.text = (if (e.bool("isError")) "⚠  " else "") + e.str("text").orEmpty()
                    v.setTextColor(if (e.bool("isError")) (K.err and 0x00FFFFFF) or (0xCC shl 24) else K.dim)
                    v.type(Type.Callout)
                }
                "divider" -> {
                    v.text = e.str("text").orEmpty().ifEmpty { "Compacted" }
                    v.setTextColor(K.faint)
                    v.type(Type.Caption)
                    v.setBackgroundColor(K.bg)
                    v.setPadding(dp(10), dp(4), dp(10), dp(4))
                    (v.layoutParams as android.widget.FrameLayout.LayoutParams).apply {
                        width = ViewGroup.LayoutParams.WRAP_CONTENT; gravity = Gravity.CENTER; topMargin = dp(16); bottomMargin = dp(10)
                    }
                    v.gravity = android.view.Gravity.CENTER
                }
                else -> { v.text = e.str("text").orEmpty(); v.setTextColor(K.dim); v.type(Type.Callout) }
            }
            if (e.str("kind") != "divider") v.gravity = android.view.Gravity.START
            if (e.str("kind") != "tool" && e.str("kind") != "thinking") { v.maxLines = Int.MAX_VALUE; v.ellipsize = null }
        }
    }

    private fun newHere() {
        val snap = link?.snapshot?.value ?: return Quiet.say(this, "Not connected")
        val chat = snap.chatsById()[chatId]
        val window = snap.objs("windows").firstOrNull { w -> w.objs("tabs").any { it.str("chatId") == chatId } }
            ?: snap.objs("windows").firstOrNull { it.str("id") == chat?.str("windowId") }
            ?: return Quiet.say(this, "This chat's window isn't open any more.")
        val providers = link?.welcome?.value?.objs("providers").orEmpty()
        lateinit var s: Sheet
        s = Sheet(this).show {
            title("New chat in ${window.str("name") ?: "this window"}")
            for (p in providers) {
                val pid = p.str("id") ?: continue
                item("${p.str("name") ?: pid} chat", glyph = providerMark(pid), checked = pid == chat?.str("provider"), tag = "New ${p.str("name")} chat") {
                    s.dismiss()
                    act(dev.kore.link.node.Control.newChat(window.str("id") ?: "", pid)) { r ->
                        r.str("chatId")?.let { startActivity(android.content.Intent(this@ChatActivity, ChatActivity::class.java).putExtra("chat", it)) }
                            ?: Quiet.say(this@ChatActivity, "Started on $macName")
                    }
                }
            }
            item("From History", glyph = "From History", chevron = true) {
                dismiss()
                startActivity(android.content.Intent(this@ChatActivity, HistoryActivity::class.java).putExtra("window", window.str("id")))
            }
        }
    }
}

private class ImageRef(val ref: String, val name: String?)

private class Row(context: android.content.Context) : android.widget.FrameLayout(context), PickRow {
    override var menu: ((View) -> Unit)? = null
    var key: String? = null
}
