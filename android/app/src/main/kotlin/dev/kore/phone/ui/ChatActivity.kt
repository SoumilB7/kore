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

/** One chat: the last entries of its transcript, live, newest at the bottom, with a composer and its cards. */
class ChatActivity : NodeActivity(), dev.kore.phone.ChatContent {
    private val chatId by lazy { intent.getStringExtra("chat") ?: "" }
    private val transcript by lazy { Transcript(chatId) }
    private lateinit var list: RecyclerView
    private val adapter = Entries()
    private var follow: Job? = null
    private var results: Job? = null
    private lateinit var actions: ChatActions
    // Until the first page arrives: Kore may be loading this chat on the Mac.
    private lateinit var opening: LinearLayout
    private lateinit var openingSpinner: Spinner
    private lateinit var leadLogo: android.widget.ImageView
    private lateinit var leadSpin: Spinner
    private lateinit var leadPrompt: PromptMark
    /** Follows the transcript's end while the reader is there (FollowEnd); "↓ New" when they read above. */
    private val ending by lazy { FollowEnd(dp(48)) }
    /** The reader's own fold is being laid out: rows it brings aren't "↓ New". */
    private var own = false
    private lateinit var jump: TextView
    private var settleQueued = false
    private var laidHeight = 0
    private lateinit var openingText: TextView
    private lateinit var retry: TextView
    private var openTimeout: Job? = null
    private var loaded = false
    private var provider: String? = null
    /** The box this chat runs on (its alias); null on the Mac: a sender elsewhere shows its device. */
    private var device: String? = null

    private var menuButton: android.view.View? = null
    /** Asked for the earlier conversation; the row says so until the transcript grows. */
    private var askedEarlier = false

    override fun body(): View = column().apply {
        // The chat's one new mark: ⋮ opens its sheet (rename, compact, show on the Mac, close).
        menuButton = barButton(barTitle, "⋮", "More") { actions.openMenu() }.apply { visibility = View.GONE }
        // ＋: a new chat beside this one, on the same device (phase 18 §3).
        barButton(barTitle, "＋", "New chat here") { newHere() }
        // The bar's lead: the CLI's logo, the spinner while a turn runs (spec §5, §6 Chat).
        leadLogo = android.widget.ImageView(this@ChatActivity)
        leadSpin = Spinner(this@ChatActivity, Tone.spinClaude).apply { visibility = View.GONE }
        barLead.addView(leadLogo, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        barLead.addView(leadSpin, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        leadPrompt = PromptMark(this@ChatActivity).apply { visibility = View.GONE }
        barLead.addView(leadPrompt, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        // Opening (spec §6): a 28 spinner over "Opening on {device}" (Callout, dim), centred.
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
        // A selection opening or closing in a row tells the list (`PickWatch`): it holds still meanwhile.
        list = object : RecyclerView(this@ChatActivity), PickWatch {
            override fun picking(v: TextView, on: Boolean) = this@ChatActivity.picking(v, on)
        }.apply {
            // Each finished layout (rows came, a row grew, the keyboard, a rotation) settles the end once.
            layoutManager = object : LinearLayoutManager(this@ChatActivity) {
                override fun onLayoutCompleted(state: RecyclerView.State?) {
                    super.onLayoutCompleted(state)
                    if (!settleQueued) { settleQueued = true; list.post { settleQueued = false; settle() } }
                }
                // Text taking focus for a selection (`TextPick`) leaves the list where it is.
                override fun onRequestChildFocus(parent: RecyclerView, state: RecyclerView.State, child: View, focused: View?) = true
            }.apply { stackFromEnd = true }
            // Rows change in place as text streams in: no fade or slide on each update.
            itemAnimator = null
            adapter = this@ChatActivity.adapter
            // On a board, a sideways fling moves to the next or previous chat on it.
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
            // Only the reader's own scroll stops following the end; back near the end, it follows again.
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrollStateChanged(rv: RecyclerView, state: Int) {
                    if (state == RecyclerView.SCROLL_STATE_DRAGGING) ending.touched()
                    if (state == RecyclerView.SCROLL_STATE_IDLE && ending.holding) {
                        if (ending.released(gapToEnd())) toEndNow(smooth = true)
                        showFollow()
                    }
                }
                override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) {
                    // (0, 0) is a layout that changed the rows shown, not a scroll: settle() has it.
                    if (dx == 0 && dy == 0) return
                    val holding = ending.holding
                    ending.scrolled(gapToEnd())
                    if (holding) showFollow()
                }
            })
        }
        // What came below the rows the reader sees, while they read above: "↓ New".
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
        // The transcript fills the space; while the chat opens, its state sits in the middle of it.
        addView(android.widget.FrameLayout(this@ChatActivity).apply {
            addView(list, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(opening, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
            addView(jump, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(10) })
        }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
        // No rule above the composer: its lift sets it apart (spec §3).
        clipChildren = false
        actions = ChatActions(this@ChatActivity, chatId) { link }
        actions.sent = { toEnd(smooth = true) }
        addView(actions.view)
    }

    override fun onStart() {
        super.onStart()
        // The composer's kept attachments (back from the camera, maybe in a new process) show at once.
        actions.shown()
        val link = link ?: return
        // Subscribed before the open goes out: the transcript flow keeps no replay, so a late
        // collector would miss the first page.
        follow = kore.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            link.transcripts.collect { m ->
                if (transcript.apply(m)) {
                    val entries = transcript.entries
                    runOnUiThread {
                        val opened = !loaded
                        if (!loaded) { loaded = true; openTimeout?.cancel(); opening.visibility = View.GONE }
                        val grewAtTop = entries.isNotEmpty() && adapter.firstId != null && entries.first().str("id") != adapter.firstId
                        if (grewAtTop) askedEarlier = false
                        // The earlier conversation came above a reader up the page: what they read stays where it was.
                        val keep = if (grewAtTop && !ending.following) shownTop() else null
                        adapter.earlier = transcript.hasEarlier || entries.firstOrNull()?.str("kind") == "divider"
                        adapter.submit(entries)
                        keep?.let { (key, top) -> adapter.positionOf(key).takeIf { it >= 0 }?.let { lm.scrollToPositionWithOffset(it, top - list.paddingTop) } }
                        // Opened: at the end.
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

    /** Px of the transcript below the view: 0 at the end; large when its last row isn't laid out. */
    private fun gapToEnd(): Int {
        val n = adapter.itemCount
        if (n == 0) return 0
        val last = lm.findViewByPosition(n - 1) ?: return Int.MAX_VALUE / 2
        return maxOf(0, lm.getDecoratedBottom(last) - (list.height - list.paddingBottom))
    }

    /** After a layout: following, the end comes back into view (at once after a resize). */
    private fun settle() {
        val resized = list.height != laidHeight
        laidHeight = list.height
        if (ending.laidOut(gapToEnd(), resized)) toEndNow(smooth = !resized)
        showFollow()
    }

    /** To the end and following it: opened, sent, or "↓ New". */
    private fun toEnd(smooth: Boolean) {
        ending.toEnd()
        showFollow()
        toEndNow(smooth)
    }

    /** Scrolls to the end: smoothly when it's close and laid out, else at once. */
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

    /**
     * Following, the list grows from its end (a streaming row keeps its bottom); reading above,
     * from its top, so a row growing at the bottom of the view doesn't move what's read. The
     * button shows only while something came below.
     */
    private fun showFollow() {
        // Not under the reader's finger: it changes once their scroll comes to rest.
        if (lm.stackFromEnd != ending.following && !ending.holding && !list.isComputingLayout) {
            // A flip drops the layout's anchor (it would lay out from the top, or the end): reading
            // above, the row they see is pinned where it is. Following, the end is where it lands.
            val pin = if (ending.following) null else lm.findFirstVisibleItemPosition().takeIf { it >= 0 }
                ?.let { p -> lm.findViewByPosition(p)?.let { p to lm.getDecoratedTop(it) } }
            lm.stackFromEnd = ending.following
            pin?.let { (p, top) -> lm.scrollToPositionWithOffset(p, top - list.paddingTop) }
        }
        val v = if (ending.jump) View.VISIBLE else View.GONE
        if (jump.visibility != v) jump.visibility = v
    }

    /** Text views holding a selection now (their toolbar open). */
    private val picked = HashSet<TextView>()

    /**
     * A selection opened or closed in the transcript. Open, the reader holds the list: it stops
     * following and grows from its top, so what's under the handles stays; rows holding it aren't
     * redrawn. Closed, those rows take what came meanwhile and the end is followed again.
     */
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
        // After the toolbar's own teardown: the held rows draw again, then the end settles.
        list.post {
            if (ending.picking) return@post
            adapter.release()
            showFollow()
            settle()
        }
    }

    /** [row] holds a picked text view: an update to it waits for the selection to end. */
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

    /** The first row the reader sees (not the Earlier row): its key and its top. */
    private fun shownTop(): Pair<String, Int>? {
        var p = lm.findFirstVisibleItemPosition()
        if (p < 0) return null
        if (adapter.keyAt(p) == "earlier") p++
        val v = lm.findViewByPosition(p) ?: return null
        return (adapter.keyAt(p) ?: return null) to lm.getDecoratedTop(v)
    }

    /** Asks the Mac for this chat; it may load it in the background first. */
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

    /** A rotation keeps this screen (the manifest's configChanges): the draft, the scroll and an open sheet stay; the field's lines follow (spec §7). */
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
        // Shown here: read, as of what it last did.
        chat?.let { kore.seen.opened(chatId, (it["lastAt"] as? kotlinx.serialization.json.JsonPrimitive)?.content?.toLongOrNull()) }
        actions.render(chat, snapshot)
        adapter.queued = (chat?.get("queued") as? kotlinx.serialization.json.JsonPrimitive)?.content?.toIntOrNull() ?: 0
        // A chat not in the snapshot yet keeps what it showed (no fold-and-unfold on a reconnect).
        if (chat != null) adapter.running = chat.bool("running")
        adapter.canFork = chat?.obj("can")?.let { if (it.containsKey("fork")) it.bool("fork") else null }
        adapter.rescue = ControlModel.rescue(chat?.obj("rescue")) { at -> whenText(at) }
        menuButton?.visibility = if (chat != null && (chat.containsKey("controls") || link.hasControl(snapshot))) View.VISIBLE else View.GONE
        val was = provider
        provider = chat?.str("provider") ?: provider
        device = chat?.str("device")
        // A summary row names the CLI: drawn again if it only now became known.
        if (provider != was) adapter.notifyDataSetChanged()
        barTitle.text = chat?.str("title") ?: "Chat"
        // The lead: the logo, or the spinner in the CLI's colour while a turn runs.
        // Between turns, a sub-agent or a background command keeps it working (link 1.13).
        val waiting = Waiting.of(chat)
        val working = chat?.bool("running") == true || waiting != null
        // Only background commands, the model idle or waiting on you: ">_" leads, and the bar's
        // symbols drop the ">_" it would repeat (bg-command-cue C).
        val prompt = Waiting.promptOnly(chat)
        barAfter.showWaiting(if (prompt) waiting?.let { w -> Waiting(w.agents, 0).takeIf { it.agents > 0 } } else waiting)
        leadPrompt.visibility = if (prompt) View.VISIBLE else View.GONE
        leadPrompt.needsYou = prompt && chat?.str("state") == "needsYou"
        val arsenal = arsenalOn(chat?.str("arsenal"))
        provider?.let { leadLogo.setImageResource(providerLogo(it)) }
        leadLogo.imageTintList = logoTint(arsenal)?.let { android.content.res.ColorStateList.valueOf(it) }
        leadSpin.tint = workTint(provider, arsenal)
        leadPrompt.tint = leadSpin.tint
        leadPrompt.ring = Tone.bg
        leadLogo.visibility = if (working || prompt) View.INVISIBLE else View.VISIBLE
        leadSpin.visibility = if (working && !prompt) View.VISIBLE else View.GONE
        barLead.visibility = if (provider != null) View.VISIBLE else View.GONE
    }

    /** "4:00 PM" today, else "Thu 9:00 AM", in the phone's own clock style. */
    private fun whenText(at: Long): String {
        val time = android.text.format.DateFormat.getTimeFormat(this).format(java.util.Date(at))
        val same = android.text.format.DateUtils.isToday(at)
        return if (same) "at $time" else java.text.SimpleDateFormat("EEE", java.util.Locale.getDefault()).format(java.util.Date(at)) + " " + time
    }

    /** The earlier conversation: Kore's earlier entries first, else the CLI's history before a compaction. */
    private fun loadEarlier() {
        val l = link ?: return
        askedEarlier = true
        adapter.notifyItemChanged(0)
        l.post(if (transcript.hasEarlier) dev.kore.link.node.Control.txMore(chatId) else dev.kore.link.node.Control.txEarlier(chatId))
        list.postDelayed({ if (askedEarlier) { askedEarlier = false; adapter.earlier = transcript.hasEarlier; adapter.submit(transcript.entries) } }, 8_000)
    }

    /**
     * Long-press a message: Copy, Fork from here / Fork after this, and Roll back to here (the Mac's
     * rollback); on a table, Copy table first, as the Mac's table Copy copies it ([TableCopy]).
     */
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

    /** A tool's file changes: one file opens its diff; several list first. */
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

    /** What the list shows: an entry, or a finished stretch of work folded into one line. */
    private sealed class Item {
        data class One(val e: JsonObject) : Item()
        /** The conversation before this page: one quiet row at the top. */
        object Earlier : Item()
        /** A rescue row under the turn: Retry, Continue, "Continues at …" ×. */
        data class Rescue(val line: ControlModel.RescueLine) : Item()
        data class Work(val key: String, val steps: List<JsonObject>, val open: Boolean) : Item()
        /** The running turn's current step, one line by the spinner (`LiveWork`). */
        data class Live(val e: JsonObject) : Item()
        /** The turn runs with nothing of it on screen yet: the spinner and "Working…". */
        object Pending : Item()
        /** Messages waiting behind the running turn or a compaction (the Mac's queued rows), counted. */
        data class Queued(val count: Int) : Item()
    }

    private inner class Entries : RecyclerView.Adapter<RecyclerView.ViewHolder>() {
        private var entries: List<JsonObject> = emptyList()
        private var items: List<Item> = emptyList()
        private val open = HashSet<String>()
        private val openTools = HashSet<String>()
        /** The "Worked" row just opened or closed: its chevron turns on the next bind. */
        private var turned: String? = null
        /** Rows whose update waited while they held a selection, by key: drawn on [release]. */
        private val held = HashSet<String>()

        /** The selection ended: the rows it held take what came meanwhile. */
        fun release() {
            val keys = held.toList()
            held.clear()
            for (k in keys) positionOf(k).takeIf { it >= 0 }?.let(::notifyItemChanged)
        }
        var queued = 0
            set(value) { if (field != value) { field = value; rebuild() } }
        /** A turn runs: its last steps stay out as live lines; when it ends they fold. */
        var running = false
            set(value) { if (field != value) { field = value; rebuild() } }
        var earlier = false
        /** Null when the Mac doesn't offer forks; false while it can't fork now. */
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

        /** Runs of tool, thinking and agent rows fold into "Worked · N steps"; a running turn's last 3 stay out, one line each. */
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
            // Only what changed is drawn again: a streaming answer rebinds its own row, not the page.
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

        /** The few cheap rows (Earlier, the spinner) are always drawn again; an entry only when it changed. */
        private fun sameContent(a: Item, b: Item): Boolean = when {
            a is Item.One && b is Item.One -> a.e === b.e || a.e == b.e
            a is Item.Work && b is Item.Work -> a.steps.size == b.steps.size && a.open == b.open
            a is Item.Live && b is Item.Live -> a.e === b.e || a.e == b.e
            a is Item.Pending && b is Item.Pending -> true
            a is Item.Rescue && b is Item.Rescue -> a == b
            else -> false
        }

        /** One entry's row again (its tool opened, its thumbnail came). */
        private fun changed(id: String?) {
            val i = items.indexOfFirst { it is Item.One && it.e.str("id") == id }
            if (i >= 0) notifyItemChanged(i)
        }

        override fun getItemCount() = items.size

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int) = object : RecyclerView.ViewHolder(
            Row(this@ChatActivity).apply {
                layoutParams = RecyclerView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                addView(label("", 15f), android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                // The rule a compaction divider sits on; hidden for every other row.
                addView(View(this@ChatActivity).apply { setBackgroundColor(K.line); visibility = View.GONE },
                    0, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1, Gravity.CENTER_VERTICAL))
                // An answer's render tree as real views (code and tables scroll sideways).
                addView(LinearLayout(this@ChatActivity).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE },
                    android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                        topMargin = dp(6); bottomMargin = dp(6)
                    })
                // The running step's spinner (it ticks only while shown).
                addView(Spinner(this@ChatActivity, Tone.spinClaude).apply { visibility = View.GONE },
                    android.widget.FrameLayout.LayoutParams(dp(13), dp(13), Gravity.START or Gravity.CENTER_VERTICAL).apply { leftMargin = dp(16) })
            },
        ) {}

        override fun onBindViewHolder(holder: RecyclerView.ViewHolder, position: Int) {
            val frame = holder.itemView as Row
            // The row holds a selection: it isn't redrawn under the handles (a streaming answer
            // would replace its text); it takes the update once the selection ends.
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
                    // "Worked · N steps" (spec §5): Callout, faint, a 15 chevron before it that turns 90° in 120 ms when open.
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
                        // The reader's own fold: what it lays out isn't "↓ New".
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
                        // The answer's views are built once per content, not on every bind.
                        if (docBox.tag != doc) { DocViews.build(this@ChatActivity, doc, docBox); docBox.tag = doc }
                    } else bind(v, item.e)
                    if (item.e.str("kind") == "divider") rule.visibility = View.VISIBLE
                    if (TextPick.selectable(item.e.str("kind"))) {
                        // Its text picks (the toolbar's "Message…" opens the menu); beside it, a long-press does.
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

        /**
         * The running turn's current step, one quiet line by the spinner: the newest line of a
         * thought, or a tool or sub-agent as its short name · its target.
         */
        /**
         * An answer's, plan's or summary's render tree: the Mac's (`doc`), or a box's raw text
         * parsed here, only its last block again while it streams ([Markdown.cache]).
         */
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

        /**
         * A rendered answer: its text views pick (`DocViews`), every other view that would take the
         * touch (a code block's sideways scroll) opens the menu on a long-press.
         */
        private fun holdAll(v: View, hold: View.OnLongClickListener) {
            if (v is TextView && v.isTextSelectable) return
            v.setOnLongClickListener(hold)
            if (v is ViewGroup) for (i in 0 until v.childCount) holdAll(v.getChildAt(i), hold)
        }

        /**
         * A recycled row's text picks again: a selectable view detached and attached again would
         * refuse its next selection ("does not support text selection") until it's enabled anew.
         */
        override fun onViewAttachedToWindow(holder: RecyclerView.ViewHolder) = rearm(holder.itemView)

        private fun rearm(v: View) {
            // One holding a selection now is left alone: re-enabling it would drop the selection.
            if (v is TextView) { if (v.isTextSelectable && v !in picked) { v.isEnabled = false; v.isEnabled = true } }
            else if (v is ViewGroup) for (i in 0 until v.childCount) rearm(v.getChildAt(i))
        }

        /** A rescue row: the Mac's words, then its actions as accent words. */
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

        /**
         * The message, then each attachment: its thumbnail once the Mac sent it, else its name. An
         * image is marked with its ref ([ImageRef]): a tap on it opens it full screen.
         */
        /**
         * Kore's report of a chat's work (a whisper): a compact row per report, a wake's together on
         * one ground. A tap opens that chat; a long press shows the whole line with its time.
         */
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

        /** The chat a tag or a whisper names, opened: by its short id among the chats this phone knows. */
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

        /**
         * A tap on a bubble's image (where the finger went down) opens it full screen. Read from the
         * touches, not a click: the bubble's text picks, and its first tap only takes focus.
         */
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
                    // The user bubble (spec §5): l2, radius 18 18 6 18, padding 9 × 14, at most 82 % of the column.
                    v.background = corners(Tone.l2, 18, 18, 6, 18)
                    v.setPadding(dp(14), dp(9), dp(14), dp(9))
                    if (sender != null) {
                        // Another chat's: its tag just above the box; a tap opens that chat, a long press says when.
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
                    // Collapsed by default (Claude and Codex alike): one line, a tap opens the whole of it.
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
                    // A thin rule with its words in the middle: "Compacted automatically · 8:19 PM".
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

    /** A new chat in this chat's window (a box: its folder), with the CLI picked here. */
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
                    // By the window's id, on a box too: its windows say their folder as `~/…`.
                    act(dev.kore.link.node.Control.newChat(window.str("id") ?: "", pid)) { r ->
                        r.str("chatId")?.let { startActivity(android.content.Intent(this@ChatActivity, ChatActivity::class.java).putExtra("chat", it)) }
                            ?: Quiet.say(this@ChatActivity, "Started on $macName")
                    }
                }
            }
            // A past chat back, in this window (a tap in History opens it here).
            item("From History", glyph = "From History", chevron = true) {
                dismiss()
                startActivity(android.content.Intent(this@ChatActivity, HistoryActivity::class.java).putExtra("window", window.str("id")))
            }
        }
    }
}

/** Marks a sent image's place in a user bubble (its thumbnail or its name): what a tap there opens. */
private class ImageRef(val ref: String, val name: String?)

/** A chat row: its message menu, for the selection toolbar of the text it holds ([PickRow]). */
private class Row(context: android.content.Context) : android.widget.FrameLayout(context), PickRow {
    override var menu: ((View) -> Unit)? = null
    /** The item it shows (the adapter's key). */
    var key: String? = null
}
