package dev.kore.link.node

import dev.kore.link.net.LinkSession
import dev.kore.link.net.LinkZip
import dev.kore.link.net.NetFailure
import dev.kore.link.trust.Device
import dev.kore.link.trust.Raise
import java.util.Base64
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.onTimeout
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** What a node client resumes from: the last welcome's ticket and the cursors it holds. */
class NetResume(val ticket: ByteArray, val cursors: JsonObject, val commandLists: List<String>? = null)

/** Opens one link to a node (the app's [dev.kore.link.net.NetDialer]; a fake in tests). */
fun interface NodeDialer {
    /** [enrolling]: the hello went out with an enroll (first contact; the owner has to Allow it). */
    suspend fun dial(device: Device, resume: NetResume?, enrolling: () -> Unit): LinkSession
}

/** The tailnet says the node is offline: nothing to dial until it's back. */
class PeerOffline : Exception("offline")

/**
 * Signs a raise digest with the biometric `kore_raise` key, one prompt at a time: a second ask
 * while one is showing gets null at once (concurrent prompts got stuck doubled on OnePlus).
 */
fun interface RaiseSigner {
    /** The signature (DER), or null when the owner didn't give the fingerprint. */
    suspend fun sign(digest: ByteArray): ByteArray?
}

/** Lets one signature through at a time; the rest get null. */
class SingleFlight(private val inner: RaiseSigner) : RaiseSigner {
    private val busy = AtomicBoolean(false)
    override suspend fun sign(digest: ByteArray): ByteArray? {
        if (!busy.compareAndSet(false, true)) return null
        return try { inner.sign(digest) } finally { busy.set(false) }
    }
}

/**
 * One node (a Mac or a box) and the phone's link to it (phase 18 §5): dials when its
 * [NodeMachine] says so, keeps the snapshot current from deltas, queues commands made while it's
 * out of reach ([Outbox], 30 s each; a box's messages a day, its layout and closing refused: [BoxAway]), and re-follows open transcripts on every new link. No
 * periodic timers: a link quiet for over 15 s gets a probe only when something asks (the app
 * opening, the network changing), and is abandoned when nothing comes back within 5 s.
 * Messages come up as raw JSON in the wire's shapes (link 1.11 bodies).
 */
class NodeClient(
    initial: Device,
    private val scope: CoroutineScope,
    private val dialer: NodeDialer,
    private val clock: () -> Long = System::currentTimeMillis,
    private val raiseSigner: RaiseSigner? = null,
    /** The node's record changed (a node key appended on a welcome): keep it. */
    private val onRecord: (Device) -> Unit = {},
    /** An owner Mac sent its directory (`devices.set`, or a welcome's): keep the boxes it lists. */
    private val onDirectory: (List<Device>) -> Unit = {},
    machineRandom: kotlin.random.Random = kotlin.random.Random.Default,
    /**
     * The phone's own log, for its Mac when it asks (`logs.get`, 1.13): a box asking gets nothing
     * (0.3.12, LSX-6: one compromised box mustn't learn the phone's other devices). Null: this
     * client answers nothing. [onLogsAsked] runs once per ask.
     */
    private val logs: (() -> String)? = null,
    private val onLogsAsked: () -> Unit = {},
    /** Every device this phone's book holds now: a key handover's new key mustn't be another's. */
    private val records: (() -> List<Device>)? = null,
    /** A node said another device's key changed (its id, when in ms): kept for that device's line. */
    private val onKeyChanged: (java.util.UUID, Long) -> Unit = { _, _ -> },
    /** A Mac said `bye revoked`: the owner removed this phone there (0.3.12: with no other Mac, it leaves KoreNet). */
    private val onRevoked: () -> Unit = {},
    /**
     * Back on screen ([resume]): how long until the node was heard again (ms), and on what: `same`
     * (the kept link answered), `new` (a new link, the old one dead) or `cold` (no link was kept).
     */
    private val onResumed: (ms: Long, how: String) -> Unit = { _, _ -> },
) {
    private val deviceFlow = MutableStateFlow(initial)
    val device: StateFlow<Device> = deviceFlow.asStateFlow()
    val id: UUID get() = deviceFlow.value.id

    private val machine = NodeMachine(machineRandom, box = initial.kind == dev.kore.link.trust.NodeKind.BOX)
    private val stateFlow = MutableStateFlow<NodeMachine.State>(machine.state)
    val state: StateFlow<NodeMachine.State> = stateFlow.asStateFlow()

    private val welcomeFlow = MutableStateFlow<JsonObject?>(null)
    private val snapshotFlow = MutableStateFlow<JsonObject?>(null)
    private val transcriptFlow = MutableSharedFlow<JsonObject>(extraBufferCapacity = 256)
    private val attentionFlow = MutableSharedFlow<JsonObject>(extraBufferCapacity = 256)
    private val messageFlow = MutableSharedFlow<JsonObject>(extraBufferCapacity = 256)
    private val resultFlow = MutableSharedFlow<JsonObject>(extraBufferCapacity = 64)
    private val queuedFlow = MutableStateFlow<Set<String>>(emptySet())
    private val abilitiesFlow = MutableStateFlow<List<String>>(emptyList())

    /** The node's link welcome (`host`, providers, policy, caps). */
    val welcome: StateFlow<JsonObject?> = welcomeFlow.asStateFlow()
    /** Windows and chats, kept across reconnects: the app shows the last one at once. */
    val snapshot: StateFlow<JsonObject?> = snapshotFlow.asStateFlow()
    val transcripts: SharedFlow<JsonObject> = transcriptFlow.asSharedFlow()
    val attention: SharedFlow<JsonObject> = attentionFlow.asSharedFlow()
    val messages: SharedFlow<JsonObject> = messageFlow.asSharedFlow()
    /** `result {id, ok, code?, message?}`, one per command. */
    val results: SharedFlow<JsonObject> = resultFlow.asSharedFlow()
    /** Command ids waiting for the link to come back (shown as ⟳). */
    val queued: StateFlow<Set<String>> = queuedFlow.asStateFlow()
    /** What this phone may do on the node, as its welcome said. */
    val abilities: StateFlow<List<String>> = abilitiesFlow.asStateFlow()

    private val serviceAsksFlow = MutableStateFlow<List<dev.kore.link.trust.ServiceWire.Ask>>(emptyList())
    /**
     * Services on this node waiting for the owner's Allow (`service.ask`), oldest first: each
     * goes when it's answered here, answered elsewhere or over there (`service.answer` without
     * `by`), or with the link it came on.
     */
    val serviceAsks: StateFlow<List<dev.kore.link.trust.ServiceWire.Ask>> = serviceAsksFlow.asStateFlow()

    /** When the node was last up (ms). */
    @Volatile var lastSeen: Long? = null
        private set

    private sealed class Internal {
        class LinkUp(val link: LinkSession) : Internal()
        class LinkDown(val link: LinkSession, val reason: String?) : Internal()
        class DialFailed(val error: Throwable) : Internal()
        data object Enrolling : Internal()
        /** The Mac took this phone offline and parked its link: it says when it's back. */
        data object Parked : Internal()
        /** The book's record for this node changed (a Mac's directory): paused, renamed, new keys. */
        class Record(val record: Device) : Internal()
        class Allowed(val record: Device) : Internal()
    }

    private val events = Channel<Any>(Channel.UNLIMITED)
    @Volatile private var session: LinkSession? = null
    private var dialing: Job? = null
    private var actor: Job? = null
    private var expiry: Job? = null
    private val outbox = Outbox<suspend (LinkSession) -> String?>(now = clock)
    private val following = LinkedHashMap<String, Int>()
    /**
     * Followed chats not opened on this link yet (0.3.14, §7b): a new link opens only the chat on
     * screen; each other one is opened when it's shown ([setPresence]), so a phone coming back
     * doesn't take a page for every chat it follows.
     */
    private val unopened = LinkedHashSet<String>()
    @Volatile private var onScreen = true
    @Volatile private var visibleChat: String? = null
    @Volatile private var lastAid = 0
    private var ticket: ByteArray? = null
    /** The link is parked (taken offline on the Mac): nothing dials until the Mac ends it. */
    private var parked = false

    /**
     * The node's name. A box: the name its Mac gives it (the owner's rename, T-B2), up or not;
     * a Mac, or a box with no name from its Mac: its welcome's, else its record's.
     */
    val name: String
        get() {
            val d = deviceFlow.value
            if (d.kind == dev.kore.link.trust.NodeKind.BOX && d.name.isNotBlank()) return d.name
            // Before a welcome: the record's name, not the host name, so it doesn't change on connect.
            return (welcomeFlow.value?.get("host") as? JsonObject)?.get("name")?.jsonPrimitive?.contentOrNull ?: d.name.ifBlank { d.shortName }
        }

    /** Starts following the node (the app came on screen, or KoreNet turned on). */
    fun start() {
        if (actor == null) actor = scope.launch { run() }
        events.trySend(NodeMachine.Event.Start)
    }

    /**
     * The node welcomed this phone through Join (a new enroll, allowed): whatever it said before
     * (revoked, refused) is over, and the old resume ticket with it; it dials at once.
     */
    fun allowed(record: Device) {
        events.trySend(Internal.Allowed(record))
    }

    /**
     * The Mac's directory named this node: one that turned this phone away (a box waiting for the
     * Mac's push) or couldn't be reached dials again now. One the tailnet says is asleep, or that
     * was taken offline, waits for its own trigger. A box that removed this phone is named only
     * once the Mac allowed it again (a removed phone gets no directory): it starts over.
     */
    fun named() {
        val s = stateFlow.value
        if (s is NodeMachine.State.Removed && deviceFlow.value.kind == dev.kore.link.trust.NodeKind.BOX) {
            events.trySend(Internal.Allowed(deviceFlow.value))
            return
        }
        val retry = s is NodeMachine.State.Denied ||
            (s is NodeMachine.State.Away && (s.why == NodeMachine.AwayWhy.WAITING || s.why == NodeMachine.AwayWhy.UNREACHABLE))
        if (retry) post(NodeMachine.Event.Trigger)
    }

    /**
     * The book's record changed (A7): a box a Mac took offline stays listed, "taken offline", and
     * isn't dialed; brought back online, it's tried at once. A rename shows at once (T-B2).
     */
    fun recordChanged(record: Device) {
        events.trySend(Internal.Record(record))
    }

    /** Stops dialing and ends the link with a bye (the app went off screen). */
    fun stop() = post(NodeMachine.Event.Stop)

    fun post(event: NodeMachine.Event) {
        events.trySend(event)
    }

    /** Ends everything for good (the node was removed, or KoreNet left). */
    fun close() {
        session?.close()
        actor?.cancel()
        dialing?.cancel()
        expiry?.cancel()
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private suspend fun run() {
        while (true) {
            val wake = machine.wakeAt
            val event = if (wake == null) events.receive() else select {
                events.onReceive { it }
                onTimeout(maxOf(0L, wake - clock())) { NodeMachine.Event.Tick }
            }
            apply(event)
        }
    }

    private fun apply(event: Any) {
        when (event) {
            is Internal.LinkUp -> {
                dialing = null
                if (machine.state !is NodeMachine.State.Connecting && machine.state !is NodeMachine.State.AwaitingAllow) {
                    event.link.close()
                } else {
                    up(event.link)
                    machine.on(NodeMachine.Event.Connected, clock())
                    resumedAt?.let { (at, how) -> resumedAt = null; onResumed(clock() - at, how) }
                }
            }
            is Internal.LinkDown -> if (event.link === session) {
                session = null
                parked = false
                // A box hears an answer only on the link it asked on: its cards go with it.
                serviceAsksFlow.value = emptyList()
                machine.on(NodeMachine.Event.Ended(event.reason), clock())
                if (event.reason == "revoked" && deviceFlow.value.kind == dev.kore.link.trust.NodeKind.MAC) onRevoked()
            }
            is Internal.DialFailed -> {
                dialing = null
                val e = event.error
                machine.on(
                    when {
                        e is PeerOffline -> NodeMachine.Event.PeerOffline
                        // This phone's tailnet wants a sign-in (a key that expired): Sign in, not "retrying" (A3).
                        e is NetFailure && e.reason == "signedOut" -> NodeMachine.Event.SignedOut
                        e is NetFailure && e.reason.startsWith("bye ") -> NodeMachine.Event.Ended(e.reason.removePrefix("bye "))
                        // This side's own check: the Mac answered with another identity key (Kore 0.3.7). Pair again, never retried.
                        e is NetFailure && e.reason == dev.kore.link.net.NetControl.Companion.Reason.KEY_CHANGED -> NodeMachine.Event.Ended(e.reason)
                        else -> NodeMachine.Event.Failed
                    },
                    clock(),
                )
            }
            Internal.Enrolling -> machine.on(NodeMachine.Event.Enrolling, clock())
            is Internal.Record -> {
                val was = deviceFlow.value.paused
                // A node key it didn't have (a box's other node: Kore's own beside Tailscale, or the
                // one it moved to): an Away node is dialled again now, on the new key too.
                val newKey = event.record.nodeKeys.any { it !in deviceFlow.value.nodeKeys }
                if (event.record != deviceFlow.value) deviceFlow.value = event.record
                if (event.record.paused && !was) {
                    session?.close()
                    session = null
                    dialing?.cancel()
                    dialing = null
                    machine.on(NodeMachine.Event.Ended("paused"), clock())
                } else if (!event.record.paused && was) {
                    machine.on(NodeMachine.Event.Trigger, clock())
                } else if (newKey && !event.record.paused && !parked) {
                    val s = stateFlow.value
                    if (s is NodeMachine.State.Away && s.why != NodeMachine.AwayWhy.OFF && s.why != NodeMachine.AwayWhy.NET_OFF) {
                        machine.on(NodeMachine.Event.Trigger, clock())
                    }
                }
            }
            Internal.Parked -> if (session != null) {
                parked = true
                machine.on(NodeMachine.Event.Ended("paused"), clock())
            }
            // Parked: the Mac's `bye online` is the way back; a retry would only be refused.
            NodeMachine.Event.Trigger, NodeMachine.Event.PeerOnline, NodeMachine.Event.Tick -> if (!parked) machine.on(event as NodeMachine.Event, clock())
            is Internal.Allowed -> {
                ticket = null
                if (event.record != deviceFlow.value) deviceFlow.value = event.record
                machine.on(NodeMachine.Event.Allowed, clock())
            }
            NodeMachine.Event.Stop, NodeMachine.Event.SignedOut -> {
                dialing?.cancel()
                dialing = null
                session?.close()
                session = null
                parked = false
                machine.on(event as NodeMachine.Event, clock())
            }
            is NodeMachine.Event -> machine.on(event, clock())
        }
        if (machine.state == NodeMachine.State.Connecting && dialing == null && session == null) {
            // A box its Mac took offline: listed, never dialed.
            if (deviceFlow.value.paused && deviceFlow.value.kind == dev.kore.link.trust.NodeKind.BOX) machine.on(NodeMachine.Event.Ended("paused"), clock()) else dial()
        }
        stateFlow.value = machine.state
    }

    private fun dial() {
        val device = deviceFlow.value
        val resume = ticket?.let { NetResume(it, cursors(), listsForHello()) }
        dialing = scope.launch {
            val outcome = runCatching { dialer.dial(device, resume) { events.trySend(Internal.Enrolling) } }
            events.trySend(outcome.fold({ Internal.LinkUp(it) }, { Internal.DialFailed(it) }))
        }
    }

    /** 0.3.13: a box's "/" lists by hash, as they came on this phone's links. */
    private val commandLists = java.util.concurrent.ConcurrentHashMap<String, JsonArray>()

    /** The lists a new link starts with: those the chats here name (the rest let go first). */
    private fun listsForHello(): List<String> {
        val named = (snapshotFlow.value?.get("chats") as? JsonArray).orEmpty().mapNotNull { (it as? JsonObject)?.str("commandsHash") }.toSet()
        commandLists.keys.retainAll(named)
        return commandLists.keys.sorted()
    }

    private fun cursors(): JsonObject = buildJsonObject {
        put("attn", buildJsonObject { put("aid", lastAid) })
        snapshotFlow.value?.get("rev")?.jsonPrimitive?.intOrNull?.let { rev -> put("snapshot", buildJsonObject { put("rev", rev) }) }
    }

    private fun up(link: LinkSession) {
        session = link
        lastSeen = clock()
        val peer = link.peer
        ticket = peer.ticket
        abilitiesFlow.value = peer.abilities
        if (peer.record != deviceFlow.value) {
            deviceFlow.value = peer.record
            onRecord(peer.record)
        }
        peer.directory?.mapNotNull(Device::fromJson)?.let { if (it.isNotEmpty()) onDirectory(it) }
        scope.launch {
            for (data in link.incoming) {
                val message = runCatching { Json.parseToJsonElement(data.decodeToString()).jsonObject }.getOrNull() ?: continue
                route(message)
            }
        }
        scope.launch { events.trySend(Internal.LinkDown(link, link.ended.await().removePrefix("bye ").takeIf { it != "closed" })) }
        link.send(Control.presence(onScreen, visibleChat).bytes())
        val shown = visibleChat.takeIf { onScreen }
        val open = synchronized(following) {
            unopened.clear()
            following.keys.filterTo(unopened) { it != shown }
            shown?.let { following[it] }
        }
        if (shown != null && open != null) link.send(Control.txOpen(shown, open).bytes())
        // Sent on a link that went before the answer: asked again, under the same id.
        synchronized(across) { across.filterValues { it.sent }.mapValues { it.value.again } }.forEach { (id, again) -> link.send(Control.envelope(id, again).bytes()) }
        scope.launch { flush(link) }
    }

    // MARK: liveness

    private val probing = AtomicBoolean(false)

    /**
     * The app opened, the screen came on, the network changed: a node out of reach is tried at
     * once, and a link quiet for over [QUIET_MS] gets one probe; nothing back within [PROBE_MS]
     * and it's abandoned and made again (a socket dead after sleep says nothing).
     */
    fun reconnectNow() {
        val link = session
        if (link == null) {
            post(NodeMachine.Event.Trigger)
            return
        }
        if (clock() - link.lastInbound < QUIET_MS || !probing.compareAndSet(false, true)) return
        scope.launch {
            try {
                // KoreNet's own ping on stream 0: its pong overtakes any stream traffic.
                val pong = link.ping() ?: return@launch
                val alive = withTimeoutOrNull(PROBE_MS) { pong.await() } != null
                if (alive && session === link) resumedAt?.let { (at, _) -> resumedAt = null; onResumed(clock() - at, "same") }
                if (!alive && session === link) link.close("abandoned")
            } finally {
                probing.set(false)
            }
        }
    }

    /** Back on screen at (ms), and how the node is being reached: reported once it's heard ([onResumed]). */
    @Volatile private var resumedAt: Pair<Long, String>? = null

    /**
     * The app is back on screen. A kept link gets one ping, answered within [RESUME_PROBE_MS] or
     * dropped and made again at once with the cursors (the screen keeps showing what it had, and
     * says Reconnecting only past its own wait); with no link, the node is tried now.
     */
    fun resume() {
        val link = session
        if (link == null) {
            resumedAt = clock() to "cold"
            post(NodeMachine.Event.Trigger)
            return
        }
        val at = clock()
        resumedAt = at to "new"
        if (!probing.compareAndSet(false, true)) return
        scope.launch {
            try {
                val pong = link.ping() ?: return@launch
                val alive = withTimeoutOrNull(RESUME_PROBE_MS) { pong.await() } != null
                if (alive && session === link) {
                    resumedAt = null
                    onResumed(clock() - at, "same")
                } else if (!alive && session === link) link.close("abandoned")
            } finally {
                probing.set(false)
            }
        }
    }

    /** Chats it last heard as working (a snapshot's), less those whose turn ended since (`attn.event turn`). */
    private val endedSince = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    /** A chat this phone follows (open in a screen) is still working, as last heard. */
    fun followsWork(): Boolean {
        val chats = snapshotFlow.value?.get("chats") as? JsonArray ?: return false
        val followed = synchronized(following) { following.keys.toSet() }
        return chats.any { c ->
            val o = c as? JsonObject ?: return@any false
            val id = o.str("id") ?: return@any false
            id in followed && id !in endedSince && o.str("state") == "working"
        }
    }

    // MARK: presence and transcripts

    /** The app on screen or not, and the chat it shows: off screen a node sends attention only. */
    fun setPresence(onScreen: Boolean, chat: String? = null) {
        post(NodeMachine.Event.Screen(onScreen))
        this.onScreen = onScreen
        visibleChat = if (onScreen) chat else null
        val link = session
        link?.send(Control.presence(onScreen, visibleChat).bytes())
        // A followed chat this link hasn't opened, shown now: opened (its page) as it shows.
        val shown = visibleChat
        val open = shown?.let { synchronized(following) { if (unopened.remove(it)) following[it] else null } }
        if (link != null && shown != null && open != null) link.send(Control.txOpen(shown, open).bytes())
        ackShown()
    }

    val chatOnScreen: String? get() = visibleChat

    /**
     * 0.3.14 (S6c, F30): each box chat's last turn end heard here and seen nowhere yet, its `aid`
     * (a state's own for its recent ones) and when it ended. Shown here it's acked (`attn.ack`);
     * seen elsewhere (`attn.event seen`) it goes.
     */
    private val unseen = java.util.concurrent.ConcurrentHashMap<String, Pair<Int, Double>>()

    private fun heard(message: JsonObject) {
        if (deviceFlow.value.kind != dev.kore.link.trust.NodeKind.BOX) return
        val aid = message["aid"]?.jsonPrimitive?.intOrNull ?: return
        fun at(turn: JsonObject) = turn["at"]?.jsonPrimitive?.doubleOrNull ?: 0.0
        fun ended(turn: JsonObject) {
            val chatId = turn.str("chatId") ?: return
            unseen.merge(chatId, aid to at(turn)) { held, now -> if (now.first >= held.first) now else held }
        }
        val turn = message["turn"] as? JsonObject
        when {
            message.str("t") == "attn.state" -> (message["recent"] as? JsonArray)?.forEach { (it as? JsonObject)?.let(::ended) }
            message.str("op") == "turn" -> turn?.let(::ended)
            message.str("op") == "seen" -> message.str("key")?.let { key ->
                if (turn != null) unseen.computeIfPresent(key) { _, held -> held.takeIf { it.second > at(turn) } }
            }
        }
        ackShown()
    }

    /** The box chat on screen: what ended in it is seen. */
    private fun ackShown() {
        val chatId = visibleChat?.takeIf { onScreen } ?: return
        if (session == null || machine.state != NodeMachine.State.Up) return
        val seen = unseen.remove(chatId)?.first ?: return
        command(Control.attnAck(chatId, seen))
    }

    fun openTranscript(chatId: String, last: Int = 60) {
        synchronized(following) {
            following[chatId] = last
            unopened.remove(chatId)
        }
        session?.send(Control.txOpen(chatId, last).bytes())
    }

    fun closeTranscript(chatId: String) {
        synchronized(following) {
            following.remove(chatId)
            unopened.remove(chatId)
        }
        session?.send(Control.txClose(chatId).bytes())
    }

    // MARK: commands

    /** Sends a message to the chat; returns the command id its `result` carries. */
    fun send(chatId: String, text: String, blobs: List<String> = emptyList()): String = command(Control.send(chatId, text, blobs))
    fun setMode(chatId: String, modeId: String): String = command(Control.setMode(chatId, modeId))
    fun stop(chatId: String): String = command(Control.stop(chatId))

    /**
     * A card answer, over the card as last seen; null when the card is gone. Always a plain tap,
     * Allow on a risky card (`risk`) too (owner, 2026-11-20): the fingerprint is only for raises.
     */
    fun answer(chatId: String, cardId: String, action: String, answers: Map<String, List<String>>? = null): String? {
        card(chatId, cardId) ?: return null
        return issue {
            val card = card(chatId, cardId) ?: return@issue null
            val digest = card.str("digest") ?: return@issue null
            Control.answer(chatId, cardId, action, digest, answers).toString()
        }
    }

    /**
     * A new `kore_raise` public key (a fingerprint enrolled on the phone made the old one void), for
     * a Mac: taken only once its owner Allows it. Its one `result` (`raise.key:<id>`) comes after
     * Allow, Deny or the Mac's 100 s; `offline` without a link, `timeout` if none comes.
     */
    suspend fun raiseKey(pub: ByteArray): JsonObject {
        val link = session ?: return failure("raise.key", "offline")
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "raise.key:$id" } }
        link.send(Control.raiseKey(id, Base64.getEncoder().encodeToString(pub)).bytes())
        return withTimeoutOrNull(RAISE_KEY_MS) { answer.await() } ?: run { answer.cancel(); failure("raise.key:$id", "timeout") }
    }

    /**
     * Leave KoreNet, said to this Mac before the phone signs out: true once it forgot this phone,
     * false without a link or after [LEAVE_MS] (the Mac retires the record itself on the next Allow).
     */
    suspend fun leave(): Boolean {
        val link = session ?: return false
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "leave:$id" } }
        link.send(Control.leave(id).bytes())
        val said = withTimeoutOrNull(LEAVE_MS) { answer.await() } ?: run { answer.cancel(); return false }
        return said["ok"]?.jsonPrimitive?.booleanOrNull == true
    }

    /** Sends a [Control] command; returns the id its `result` carries. */
    fun command(cmd: JsonObject): String = issue(type = cmd.str("type")) { cmd.toString() }

    /**
     * Sends a [Control] command and waits for its `result`. A command queued while the node is
     * out of reach waits with it; no answer gives `timeout`, and a command still queued then is
     * taken out, so what the caller reported as unanswered never runs later.
     */
    suspend fun call(cmd: JsonObject, timeoutMs: Long = 45_000): JsonObject {
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == id } }
        issue(id, cmd.str("type")) { cmd.toString() }
        return withTimeoutOrNull(timeoutMs) { answer.await() } ?: run {
            answer.cancel()
            if (outbox.remove(id)) {
                queuedFlow.value = outbox.ids()
                armExpiry()
            }
            failure(id, "timeout")
        }
    }

    /** A command that outlives its link: [again] goes on the next one, once [sent] on the last. */
    private class Across(val again: JsonObject) { var sent = false }
    private val across = LinkedHashMap<String, Across>()

    /**
     * [call] for a command that takes a while and that the node runs once (`chat.copyVia`): when the
     * link goes before its answer, the next link asks [again], which never runs it twice. Sent, and
     * the node away for [awayMs] on end: a "timeout" then, as for one that never answers.
     */
    suspend fun callAcross(cmd: JsonObject, again: JsonObject, timeoutMs: Long, awayMs: Long = timeoutMs): JsonObject {
        val id = UUID.randomUUID().toString()
        val mine = Across(again)
        synchronized(across) { across[id] = mine }
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == id } }
        val gone = CompletableDeferred<Unit>()
        val watch = scope.launch(start = CoroutineStart.UNDISPATCHED) {
            stateFlow.map { it == NodeMachine.State.Up }.distinctUntilChanged().collectLatest { up ->
                if (up) return@collectLatest
                delay(awayMs)
                if (synchronized(across) { mine.sent }) gone.complete(Unit)
            }
        }
        try {
            issue(id) { synchronized(across) { mine.sent = true }; cmd.toString() }
            return withTimeoutOrNull(timeoutMs) { select { answer.onAwait { it }; gone.onAwait { null } } } ?: run {
                val unsent = outbox.remove(id)
                if (unsent) {
                    queuedFlow.value = outbox.ids()
                    armExpiry()
                }
                failure(id, if (unsent) "expired" else "timeout")
            }
        } finally {
            answer.cancel()
            watch.cancel()
            synchronized(across) { across.remove(id) }
        }
    }

    /** An on-demand read ([Control.historyList], [Control.diffGet], `raise.chal`): its reply, or the refusing `result`. */
    suspend fun read(request: JsonObject, timeoutMs: Long = 15_000): JsonObject? = readOn(session ?: return null, request, timeoutMs)

    private suspend fun readOn(link: LinkSession, request: JsonObject, timeoutMs: Long = 15_000): JsonObject? {
        val type = request.str("t") ?: return null
        val reply = Control.replyTo(type)
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) {
            messageFlow.first { m ->
                val mid = m.str("id")
                (m.str("t") == reply && mid == id) || (m.str("t") == "result" && (mid == "$type:$id" || mid == id))
            }
        }
        link.send(JsonObject(request + ("id" to JsonPrimitive(id))).bytes())
        return withTimeoutOrNull(timeoutMs) { answer.await() } ?: run { answer.cancel(); null }
    }

    /** A message with no answer of its own ([Control.txEarlier], [Control.txMore]); false without a link. */
    fun post(message: JsonObject): Boolean = session?.send(message.bytes()) ?: false

    /** When each CLI's usage was last asked for (ms), so screens opening often ask once a minute. */
    private val usageAsked = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /**
     * A screen that shows usage opened: each of [providers] asks the node to read its logins
     * again ([Control.accountUsage]), at most once a minute per CLI and only while the link is
     * up (never queued: the next opening asks again). The answer is the next `clis[].usage`; the
     * `result` is nobody's. Returns the CLIs asked.
     */
    fun askUsage(providers: Collection<String>): List<String> {
        val link = session ?: return emptyList()
        if (machine.state != NodeMachine.State.Up) return emptyList()
        val now = clock()
        return providers.distinct().filter { p ->
            val last = usageAsked[p]
            if (last != null && now - last < USAGE_EVERY_MS) return@filter false
            usageAsked[p] = now
            link.send(Control.envelope(UUID.randomUUID().toString(), Control.accountUsage(p)).bytes())
        }
    }

    /**
     * Raises the chat's mode (or an Arsenal tier, `arsenal.<tier>`) with the fingerprint: the node's
     * nonce, the `kore_raise` signature over `SHA256("kore-raise/1" | B | nonce | chatId | modeId)`,
     * then the `raise` command, all on one link (B is that link's). The result, or a failure:
     * `offline`, `cancelled` (no fingerprint, or a prompt already showing), `gone` (the link changed).
     */
    suspend fun raise(chatId: String, modeId: String): JsonObject {
        val signer = raiseSigner ?: return failure("raise", "denied.raiseMode")
        val link = session ?: return failure("raise", "offline")
        val chal = readOn(link, Control.raiseChallenge(chatId, modeId)) ?: return failure("raise", "timeout")
        if (chal.str("t") == "result") return chal
        val nonceText = chal.str("nonce") ?: return failure("raise", "invalid")
        val nonce = runCatching { Base64.getDecoder().decode(nonceText) }.getOrNull()?.takeIf { it.size == Raise.NONCE_SIZE }
            ?: return failure("raise", "invalid")
        val digest = Raise.digest(link.binding, nonce, chatId, modeId)
        val sig = signer.sign(digest) ?: return failure("raise", "cancelled")
        if (session !== link) return failure("raise", "gone")
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == id } }
        link.send(Control.envelope(id, Control.raise(chatId, modeId, nonceText, Base64.getEncoder().encodeToString(sig))).bytes())
        return withTimeoutOrNull(15_000) { answer.await() } ?: run { answer.cancel(); failure(id, "timeout") }
    }

    /**
     * Uploads one file for a later [send] (link 1.1: `blob.put.begin`, base64 chunks, `blob.put.end`);
     * the node answers `result {id: "blob.put:<id>", ok, blobId}`. The blob id, or null.
     */
    suspend fun upload(name: String, mime: String, bytes: ByteArray): String? =
        uploadResult(name, mime, bytes)?.takeIf { it["ok"]?.jsonPrimitive?.contentOrNull == "true" }?.str("blobId")

    /** The upload's `result` as the node answered it (its `code` and `message` when it refused); null when nothing answered. */
    suspend fun uploadResult(name: String, mime: String, bytes: ByteArray): JsonObject? {
        val link = session ?: return null
        val uploadId = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "blob.put:$uploadId" } }
        for (frame in uploadFrames(uploadId, name, mime, bytes)) if (!link.send(frame.toByteArray())) break
        return withTimeoutOrNull(60_000) { answer.await() } ?: run { answer.cancel(); null }
    }

    /** An attachment's bytes (`variant` thumb or full) for a ref in [chatId]'s transcript; null when refused. */
    /** At most [max] bytes: a device saying more is refused before any piece is kept past it. */
    suspend fun blobGet(chatId: String, ref: String, variant: String = "thumb", max: Int = BLOB_MAX): ByteArray? {
        val out = java.io.ByteArrayOutputStream()
        while (true) {
            val link = session ?: return null
            val id = UUID.randomUUID().toString()
            val answer = scope.async(start = CoroutineStart.UNDISPATCHED) {
                messageFlow.first { it.str("id") == id && (it.str("t") == "blob.chunk" || it.str("t") == "result") }
            }
            link.send(Control.blobGet(id, chatId, ref, variant, out.size()).bytes())
            val m = withTimeoutOrNull(20_000) { answer.await() } ?: run { answer.cancel(); return null }
            if (m.str("t") != "blob.chunk") return null
            val claimed = m["total"]?.jsonPrimitive?.intOrNull ?: 0
            if (claimed > max) return null
            val data = Base64.getDecoder().decode(m.str("data") ?: "")
            if (data.isEmpty() && out.size() == 0 && (m["total"]?.jsonPrimitive?.intOrNull ?: 0) > 0) return null
            out.write(data)
            val total = m["total"]?.jsonPrimitive?.intOrNull ?: return null
            if (total < 0 || total > max || out.size() > max) return null
            if (out.size() >= total || data.isEmpty()) return out.toByteArray()
        }
    }

    /**
     * One piece of the phone app this node (a Mac) offers (1.13): null when it has none, refuses,
     * or the link is down. Only while the app is open, as every link is.
     */
    suspend fun appPiece(part: String, offset: Long): dev.kore.link.update.AppPiece? {
        val link = session ?: return null
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) {
            messageFlow.first { it.str("id") == id && (it.str("t") == "blob.chunk" || it.str("t") == "result") }
        }
        link.send(Control.appGet(id, part, offset).bytes())
        val m = withTimeoutOrNull(20_000) { answer.await() } ?: run { answer.cancel(); return null }
        if (m.str("t") != "blob.chunk") return null
        val data = Base64.getDecoder().decode(m.str("data") ?: "")
        val total = m["total"]?.jsonPrimitive?.longOrNull ?: return null
        val at = m["offset"]?.jsonPrimitive?.longOrNull ?: return null
        return dev.kore.link.update.AppPiece(at, total, data)
    }

    /** Sends now when the link is up, else queues it (see [queued]), as [BoxAway] says for a box's [type]. */
    private fun issue(id: String = UUID.randomUUID().toString(), type: String? = null, make: suspend (LinkSession) -> String?): String {
        val link = session
        if (link != null && machine.state == NodeMachine.State.Up) {
            scope.launch { sendNow(link, id, make) }
        } else {
            val box = deviceFlow.value.kind == dev.kore.link.trust.NodeKind.BOX
            when (BoxAway.way(type, box)) {
                // Said after the caller has the id, as any answer comes.
                BoxAway.Way.REFUSE -> {
                    scope.launch { resultFlow.emit(failure(id, BoxAway.CODE, BoxAway.line(name))) }
                    return id
                }
                BoxAway.Way.QUEUE -> outbox.add(id, make, BoxAway.QUEUE_MS)
                BoxAway.Way.WAIT -> outbox.add(id, make)
            }
            queuedFlow.value = outbox.ids()
            armExpiry()
        }
        return id
    }

    private suspend fun sendNow(link: LinkSession, id: String, make: suspend (LinkSession) -> String?) {
        val body = runCatching { make(link) }.getOrNull() ?: return fail(id, "gone.card")
        if (!link.send("{\"t\":\"cmd\",\"id\":${quote(id)},\"cmd\":$body}".toByteArray())) fail(id, "busy")
    }

    private suspend fun flush(link: LinkSession) {
        outbox.drain().forEach { (id, make) -> sendNow(link, id, make) }
        queuedFlow.value = outbox.ids()
        armExpiry()
    }

    /** One timer, for the oldest queued command: each says `expired` when its 30 s are up. */
    private fun armExpiry() {
        expiry?.cancel()
        val at = outbox.nextExpiry() ?: return
        expiry = scope.launch {
            delay(maxOf(0, at - clock()))
            outbox.expire().forEach { fail(it, "expired") }
            queuedFlow.value = outbox.ids()
            armExpiry()
        }
    }

    private fun fail(id: String, code: String) {
        resultFlow.tryEmit(failure(id, code))
    }

    private fun failure(id: String, code: String, message: String? = null): JsonObject = buildJsonObject {
        put("t", "result"); put("id", id); put("ok", false); put("code", code)
        if (message != null) put("message", message)
    }

    /** The card as last seen (its `digest`). */
    private fun card(chatId: String, cardId: String): JsonObject? {
        val chats = snapshotFlow.value?.get("chats") as? JsonArray ?: return null
        val chat = chats.map { it.jsonObject }.firstOrNull { it.str("id") == chatId } ?: return null
        val cards = chat["cards"] as? JsonArray ?: return null
        return cards.map { it.jsonObject }.firstOrNull { it.str("id") == cardId }?.takeIf { it.str("digest") != null }
    }

    /** One ask's log, read once at its first piece, so its pieces agree; the newest few asks only. */
    private val logAsks = LinkedHashMap<String, String>()

    /**
     * `logs.get {id, offset}`: the piece of the log from `offset`, at most [LOG_PIECE] characters,
     * as `logs.chunk {id, offset, total, text}`. The first piece reads the log and says so on screen.
     */
    /**
     * The owner's name for this box, as its Mac told the box (S5: a welcome's `host.named`, or
     * `box.named`): kept in its record, so it shows while the Mac is away. A Mac's link, a blank
     * or overlong name, or an older box that says none: the record's name stays.
     */
    private fun ownerNamed(name: String?) {
        val node = deviceFlow.value
        if (node.kind != dev.kore.link.trust.NodeKind.BOX) return
        val clean = name?.trim()?.takeIf { it.isNotEmpty() && it.length <= 64 && it.none(Char::isISOControl) } ?: return
        if (clean == node.name) return
        val next = node.copy(name = clean)
        deviceFlow.value = next
        onRecord(next)
    }

    /**
     * A pinned Mac moving to a new identity key (RC1, `device.rekey`): taken only from that Mac,
     * over this session it proved with the key this phone pinned, both keys signing; the record
     * keeps the new key and the answer goes; the Mac, once it has kept that, ends the link with
     * `bye rekeyed` and it's dialled again at once. Refused: the one line why.
     */
    private fun takeRekey(message: JsonObject) {
        val node = deviceFlow.value
        if (node.kind != dev.kore.link.trust.NodeKind.MAC) return
        val link = session ?: return
        val ask = dev.kore.link.trust.Rekey.Ask.fromJson(message) ?: return
        val others = records?.invoke()?.filter { it.id != node.id }.orEmpty()
        when (val verdict = dev.kore.link.trust.Rekey.check(ask, node.id, listOf(node) + others, clock() / 1000)) {
            dev.kore.link.trust.Rekey.Verdict.Already -> link.send(Control.rekeyResult(ask.id, true).bytes())
            dev.kore.link.trust.Rekey.Verdict.Swap -> {
                // Marked an enclave key (the one handover it takes), and when, for its plain line (N5-3).
                val next = node.copy(identityKey = ask.handover.newKey, enclaveKey = true, keyChangedAt = clock())
                deviceFlow.value = next
                onRecord(next)
                link.send(Control.rekeyResult(ask.id, true).bytes())
            }
            is dev.kore.link.trust.Rekey.Verdict.Refused -> link.send(Control.rekeyResult(ask.id, false, verdict.why.line).bytes())
        }
    }

    /**
     * A service on this node asking the owner (`service.ask`): kept for the card when it's for
     * this node itself (a node asks only for its own services); anything else is answered no.
     */
    private fun takeServiceAsk(message: JsonObject) {
        val link = session ?: return
        val ask = dev.kore.link.trust.ServiceWire.Ask.fromJson(message) ?: return
        if (ask.approval.machine != deviceFlow.value.id) {
            link.send(dev.kore.link.trust.ServiceWire.answer(ask.id, null, null).bytes())
            return
        }
        serviceAsksFlow.update { asks -> (asks.filter { it.id != ask.id } + ask).takeLast(SERVICE_ASKS) }
    }

    /**
     * Allow on the service's card: the approval, `by` this phone ([me]), signed with `kore_raise`
     * (the fingerprint), answered on the link it came on. Null once sent; else why not: `cancelled`
     * (no fingerprint, or a prompt showing already), `gone` (answered or over meanwhile), `offline`.
     */
    suspend fun allowService(ask: dev.kore.link.trust.ServiceWire.Ask, me: UUID): String? {
        val signer = raiseSigner ?: return "cancelled"
        if (serviceAsksFlow.value.none { it.id == ask.id }) return "gone"
        val link = session ?: return "offline"
        val sig = signer.sign(ask.signed(me).digest) ?: return "cancelled"
        // Answered elsewhere, or the link changed, while the fingerprint showed.
        if (session !== link || serviceAsksFlow.value.none { it.id == ask.id }) return "gone"
        link.send(dev.kore.link.trust.ServiceWire.answer(ask.id, me, sig).bytes())
        serviceAsksFlow.update { asks -> asks.filter { it.id != ask.id } }
        return null
    }

    /** Deny on the service's card (the default): nothing is kept there. */
    fun denyService(ask: dev.kore.link.trust.ServiceWire.Ask) {
        if (serviceAsksFlow.value.none { it.id == ask.id }) return
        session?.send(dev.kore.link.trust.ServiceWire.answer(ask.id, null, null).bytes())
        serviceAsksFlow.update { asks -> asks.filter { it.id != ask.id } }
    }

    private fun answerLogs(message: JsonObject) {
        if (deviceFlow.value.kind != dev.kore.link.trust.NodeKind.MAC) return
        val read = logs ?: return
        val link = session ?: return
        val id = message.str("id")?.takeIf { it.length <= 64 } ?: return
        val offset = (message["offset"]?.jsonPrimitive?.intOrNull ?: 0).coerceAtLeast(0)
        val text = synchronized(logAsks) {
            logAsks[id] ?: read().also {
                logAsks[id] = it
                while (logAsks.size > 4) logAsks.remove(logAsks.keys.first())
                onLogsAsked()
            }
        }
        val start = minOf(offset, text.length)
        val piece = text.substring(start, minOf(text.length, start + LOG_PIECE))
        link.send(Control.logsChunk(id, start, text.length, piece).bytes())
    }

    private fun route(message: JsonObject) {
        messageFlow.tryEmit(message)
        when (message.str("t")) {
            "welcome" -> {
                welcomeFlow.value = message
                ownerNamed((message["host"] as? JsonObject)?.str("named"))
                // 0.3.14: a node that reads deflated bodies is told the phone does too, then gets them.
                val caps = (message["caps"] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }.orEmpty()
                if (LinkZip.CAP in caps) session?.let { link ->
                    link.send(LinkZip.capsMessage)
                    link.deflateOut()
                }
            }
            // The owner renamed this box on a Mac, which told the box (S5).
            "box.named" -> ownerNamed(message.str("name"))
            "policy" -> welcomeFlow.value?.let { w ->
                val policy = (w["policy"] as? JsonObject).orEmpty() + message.filterKeys { it != "t" && it != "seq" }
                welcomeFlow.value = JsonObject(w + ("policy" to JsonObject(policy)))
            }
            "logs.get" -> answerLogs(message)
            dev.kore.link.trust.Rekey.ASK -> takeRekey(message)
            dev.kore.link.trust.ServiceWire.ASK -> takeServiceAsk(message)
            // Over: answered on another device, timed out, or its `allow` gone.
            dev.kore.link.trust.ServiceWire.ANSWER -> dev.kore.link.trust.ServiceWire.over(message)?.let { id ->
                serviceAsksFlow.update { asks -> asks.filter { it.id != id } }
            }
            // A box (or the Mac) says a Mac's key changed there: that Mac's row says so (R1-N1).
            dev.kore.link.trust.Rekey.CHANGED -> {
                val device = message.str("device")?.let { runCatching { java.util.UUID.fromString(it) }.getOrNull() }
                val at = message.str("at")?.let { runCatching { java.time.Instant.parse(it).toEpochMilli() }.getOrNull() }
                if (device != null && at != null && device != deviceFlow.value.id) onKeyChanged(device, at)
            }
            "snapshot" -> {
                endedSince.clear()
                snapshotFlow.value = oneWindowEach(withLists(message, commandLists))
            }
            "delta" -> {
                (message["chats"] as? JsonArray)?.forEach { c -> (c as? JsonObject)?.str("id")?.let { endedSince -= it } }
                val delta = withLists(message, commandLists)
                snapshotFlow.value = snapshotFlow.value?.let { merge(it, delta) } ?: oneWindowEach(delta)
            }
            "tx.page", "tx.delta", "tx.reset" -> transcriptFlow.tryEmit(message)
            "attn.state", "attn.event" -> {
                message["aid"]?.jsonPrimitive?.intOrNull?.let { if (it > lastAid) lastAid = it }
                if (message.str("op") == "turn") (message["turn"] as? JsonObject)?.str("chatId")?.let { endedSince += it }
                heard(message)
                attentionFlow.tryEmit(message)
            }
            "result" -> resultFlow.tryEmit(message)
            // Taken offline on the Mac: the link stays, parked, until it's brought online.
            "paused" -> if (deviceFlow.value.kind == dev.kore.link.trust.NodeKind.MAC) events.trySend(Internal.Parked)
            // An owner Mac's directory: the boxes it knows (only a Mac's is taken). A box it names that
            // turned this phone away, or is out of reach, is tried again at once ([onDirectory]'s).
            "devices.set" -> if (deviceFlow.value.kind == dev.kore.link.trust.NodeKind.MAC) {
                (message["records"] as? JsonArray)?.mapNotNull { (it as? JsonObject)?.let(Device::fromJson) }?.let(onDirectory)
            }
        }
    }

    companion object {
        /** The most a `blob.get` brings: a Mac or box sends a file of at most 12 MB. */
        const val BLOB_MAX = 12 * 1024 * 1024
        const val QUIET_MS = 15_000L
        /** Characters of the log per `logs.chunk`. */
        const val LOG_PIECE = 32 * 1024
        const val PROBE_MS = 5_000L
        /** Back on screen, a kept link answers its ping this soon or a new one is made. */
        const val RESUME_PROBE_MS = 1_000L
        /** The Mac waits up to 100 s for its owner on a new fingerprint key. */
        const val RAISE_KEY_MS = 110_000L
        /** Service cards kept waiting per node, the newest last. */
        const val SERVICE_ASKS = 8
        /** Leave waits this long for each Mac's answer before signing out. */
        const val LEAVE_MS = 2_000L
        /** Bytes per upload chunk, before base64. */
        const val UPLOAD_CHUNK = 48 * 1024

        /** How often a CLI's usage is asked for at most ([askUsage]); the node reads no more often either. */
        const val USAGE_EVERY_MS = 60_000L

        /**
         * The state with each window once: a Mac before 0.3.11 listed a folder's closed window beside
         * its window opened again, under the same id (two pills for one window). The first stays.
         */
        /**
         * 0.3.13: a box names a chat's "/" list by hash after its first time on a link: each chat's
         * list kept by its hash when it came, and filled in from [kept] when only the hash did.
         */
        fun withLists(message: JsonObject, kept: MutableMap<String, JsonArray>): JsonObject {
            val chats = message["chats"] as? JsonArray ?: return message
            var filled = false
            val out = chats.map { c ->
                val chat = c as? JsonObject ?: return@map c
                val hash = chat.str("commandsHash") ?: return@map c
                val listed = chat["commands"] as? JsonArray
                if (listed != null) {
                    kept[hash] = listed
                    c
                } else {
                    kept[hash]?.let { filled = true; JsonObject(chat + ("commands" to it)) } ?: c
                }
            }
            return if (filled) JsonObject(message + ("chats" to JsonArray(out))) else message
        }

        fun oneWindowEach(state: JsonObject): JsonObject {
            val windows = state["windows"] as? JsonArray ?: return state
            val seen = HashSet<String>()
            val once = windows.filter { w -> (w as? JsonObject)?.str("id")?.let { seen.add(it) } ?: true }
            return if (once.size == windows.size) state else JsonObject(state + ("windows" to JsonArray(once)))
        }

        /** A delta onto the snapshot: windows and extras replaced when sent, chats upserted by id, removed ids dropped. */
        fun merge(snapshot: JsonObject, delta: JsonObject): JsonObject {
            val chats = LinkedHashMap<String, JsonElement>()
            snapshot["chats"]?.jsonArray?.forEach { c -> c.jsonObject.str("id")?.let { chats[it] = c } }
            delta["chats"]?.jsonArray?.forEach { c -> c.jsonObject.str("id")?.let { chats[it] = c } }
            delta["removed"]?.jsonArray?.forEach { r -> r.jsonPrimitive.contentOrNull?.let { chats.remove(it) } }
            return oneWindowEach(JsonObject(
                snapshot + mapOf(
                    "rev" to (delta["rev"] ?: snapshot["rev"] ?: JsonNull),
                    "windows" to (delta["windows"] ?: snapshot["windows"] ?: JsonArray(emptyList())),
                    "chats" to JsonArray(chats.values.toList()),
                ) + listOf("mac", "clis", "extras", "ghSignedIn", "layout").mapNotNull { k -> delta[k]?.let { k to it } }
            ))
        }

        /** The upload's messages in order (link 1.1 shapes): begin with size and SHA-256, the chunks, end. */
        fun uploadFrames(uploadId: String, name: String, mime: String, bytes: ByteArray): List<String> {
            val sha = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
            val out = ArrayList<String>()
            out += """{"t":"blob.put.begin","uploadId":${quote(uploadId)},"name":${quote(name)},"mime":${quote(mime)},"size":${bytes.size},"sha256":${quote(sha)}}"""
            var index = 0
            var at = 0
            while (at < bytes.size) {
                val end = minOf(bytes.size, at + UPLOAD_CHUNK)
                val data = Base64.getEncoder().encodeToString(bytes.copyOfRange(at, end))
                out += """{"t":"blob.put.chunk","uploadId":${quote(uploadId)},"index":${index++},"data":${quote(data)}}"""
                at = end
            }
            out += """{"t":"blob.put.end","uploadId":${quote(uploadId)}}"""
            return out
        }

        internal fun quote(s: String) = JsonPrimitive(s).toString()
    }
}

internal fun JsonObject.str(k: String): String? = (this[k] as? JsonPrimitive)?.contentOrNull
internal fun JsonObject.bytes(): ByteArray = toString().toByteArray(Charsets.UTF_8)
