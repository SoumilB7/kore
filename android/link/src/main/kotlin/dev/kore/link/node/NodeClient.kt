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

class NetResume(val ticket: ByteArray, val cursors: JsonObject, val commandLists: List<String>? = null)

fun interface NodeDialer {
    suspend fun dial(device: Device, resume: NetResume?, enrolling: () -> Unit): LinkSession
}

class PeerOffline : Exception("offline")

fun interface RaiseSigner {
    suspend fun sign(digest: ByteArray): ByteArray?
}

class SingleFlight(private val inner: RaiseSigner) : RaiseSigner {
    private val busy = AtomicBoolean(false)
    override suspend fun sign(digest: ByteArray): ByteArray? {
        if (!busy.compareAndSet(false, true)) return null
        return try { inner.sign(digest) } finally { busy.set(false) }
    }
}

class NodeClient(
    initial: Device,
    private val scope: CoroutineScope,
    private val dialer: NodeDialer,
    private val clock: () -> Long = System::currentTimeMillis,
    private val raiseSigner: RaiseSigner? = null,
    private val onRecord: (Device) -> Unit = {},
    private val onDirectory: (List<Device>) -> Unit = {},
    machineRandom: kotlin.random.Random = kotlin.random.Random.Default,
    private val logs: (() -> String)? = null,
    private val onLogsAsked: () -> Unit = {},
    private val records: (() -> List<Device>)? = null,
    private val onKeyChanged: (java.util.UUID, Long) -> Unit = { _, _ -> },
    private val onRevoked: () -> Unit = {},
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

    val welcome: StateFlow<JsonObject?> = welcomeFlow.asStateFlow()
    val snapshot: StateFlow<JsonObject?> = snapshotFlow.asStateFlow()
    val transcripts: SharedFlow<JsonObject> = transcriptFlow.asSharedFlow()
    val attention: SharedFlow<JsonObject> = attentionFlow.asSharedFlow()
    val messages: SharedFlow<JsonObject> = messageFlow.asSharedFlow()
    val results: SharedFlow<JsonObject> = resultFlow.asSharedFlow()
    val queued: StateFlow<Set<String>> = queuedFlow.asStateFlow()
    val abilities: StateFlow<List<String>> = abilitiesFlow.asStateFlow()

    private val serviceAsksFlow = MutableStateFlow<List<dev.kore.link.trust.ServiceWire.Ask>>(emptyList())
    val serviceAsks: StateFlow<List<dev.kore.link.trust.ServiceWire.Ask>> = serviceAsksFlow.asStateFlow()
    private val serviceOvers = kotlinx.coroutines.flow.MutableSharedFlow<dev.kore.link.trust.ServiceWire.Over>(extraBufferCapacity = SERVICE_ASKS)

    @Volatile var lastSeen: Long? = null
        private set

    private sealed class Internal {
        class LinkUp(val link: LinkSession) : Internal()
        class LinkDown(val link: LinkSession, val reason: String?) : Internal()
        class DialFailed(val error: Throwable) : Internal()
        data object Enrolling : Internal()
        data object Parked : Internal()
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
    private val unopened = LinkedHashSet<String>()
    @Volatile private var onScreen = true
    @Volatile private var visibleChat: String? = null
    @Volatile private var lastAid = 0
    private var ticket: ByteArray? = null
    private var parked = false

    val name: String
        get() {
            val d = deviceFlow.value
            if (d.kind == dev.kore.link.trust.NodeKind.BOX && d.name.isNotBlank()) return d.name
            return (welcomeFlow.value?.get("host") as? JsonObject)?.get("name")?.jsonPrimitive?.contentOrNull ?: d.name.ifBlank { d.shortName }
        }

    fun start() {
        if (actor == null) actor = scope.launch { run() }
        events.trySend(NodeMachine.Event.Start)
    }

    fun allowed(record: Device) {
        events.trySend(Internal.Allowed(record))
    }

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

    fun recordChanged(record: Device) {
        events.trySend(Internal.Record(record))
    }

    fun stop() = post(NodeMachine.Event.Stop)

    fun post(event: NodeMachine.Event) {
        events.trySend(event)
    }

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
                        e is NetFailure && e.reason == "signedOut" -> NodeMachine.Event.SignedOut
                        e is NetFailure && e.reason.startsWith("bye ") -> NodeMachine.Event.Ended(e.reason.removePrefix("bye "))
                        e is NetFailure && e.reason == dev.kore.link.net.NetControl.Companion.Reason.KEY_CHANGED -> NodeMachine.Event.Ended(e.reason)
                        else -> NodeMachine.Event.Failed
                    },
                    clock(),
                )
            }
            Internal.Enrolling -> machine.on(NodeMachine.Event.Enrolling, clock())
            is Internal.Record -> {
                val was = deviceFlow.value.paused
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

    private val commandLists = java.util.concurrent.ConcurrentHashMap<String, JsonArray>()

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
        synchronized(across) { across.filterValues { it.sent }.mapValues { it.value.again } }.forEach { (id, again) -> link.send(Control.envelope(id, again).bytes()) }
        scope.launch { flush(link) }
    }

    private val probing = AtomicBoolean(false)

    fun reconnectNow() {
        val link = session
        if (link == null) {
            post(NodeMachine.Event.Trigger)
            return
        }
        if (clock() - link.lastInbound < QUIET_MS || !probing.compareAndSet(false, true)) return
        scope.launch {
            try {
                val pong = link.ping() ?: return@launch
                val alive = withTimeoutOrNull(PROBE_MS) { pong.await() } != null
                if (alive && session === link) resumedAt?.let { (at, _) -> resumedAt = null; onResumed(clock() - at, "same") }
                if (!alive && session === link) link.close("abandoned")
            } finally {
                probing.set(false)
            }
        }
    }

    @Volatile private var resumedAt: Pair<Long, String>? = null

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

    private val endedSince = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    fun followsWork(): Boolean {
        val chats = snapshotFlow.value?.get("chats") as? JsonArray ?: return false
        val followed = synchronized(following) { following.keys.toSet() }
        return chats.any { c ->
            val o = c as? JsonObject ?: return@any false
            val id = o.str("id") ?: return@any false
            id in followed && id !in endedSince && o.str("state") == "working"
        }
    }

    fun setPresence(onScreen: Boolean, chat: String? = null) {
        post(NodeMachine.Event.Screen(onScreen))
        this.onScreen = onScreen
        visibleChat = if (onScreen) chat else null
        val link = session
        link?.send(Control.presence(onScreen, visibleChat).bytes())
        val shown = visibleChat
        val open = shown?.let { synchronized(following) { if (unopened.remove(it)) following[it] else null } }
        if (link != null && shown != null && open != null) link.send(Control.txOpen(shown, open).bytes())
        ackShown()
    }

    val chatOnScreen: String? get() = visibleChat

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

    fun send(chatId: String, text: String, blobs: List<String> = emptyList()): String = command(Control.send(chatId, text, blobs))
    fun setMode(chatId: String, modeId: String): String = command(Control.setMode(chatId, modeId))
    fun stop(chatId: String): String = command(Control.stop(chatId))

    fun answer(chatId: String, cardId: String, action: String, answers: Map<String, List<String>>? = null): String? {
        val digest = card(chatId, cardId)?.str("digest") ?: return null
        return issue { Control.answer(chatId, cardId, action, digest, answers).toString() }
    }

    suspend fun raiseKey(pub: ByteArray): JsonObject {
        val link = session ?: return failure("raise.key", "offline")
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "raise.key:$id" } }
        link.send(Control.raiseKey(id, Base64.getEncoder().encodeToString(pub)).bytes())
        return withTimeoutOrNull(RAISE_KEY_MS) { answer.await() } ?: run { answer.cancel(); failure("raise.key:$id", "timeout") }
    }

    suspend fun leave(): Boolean {
        val link = session ?: return false
        val id = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "leave:$id" } }
        link.send(Control.leave(id).bytes())
        val said = withTimeoutOrNull(LEAVE_MS) { answer.await() } ?: run { answer.cancel(); return false }
        return said["ok"]?.jsonPrimitive?.booleanOrNull == true
    }

    fun command(cmd: JsonObject): String = issue(type = cmd.str("type")) { cmd.toString() }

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

    private class Across(val again: JsonObject) { var sent = false }
    private val across = LinkedHashMap<String, Across>()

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

    fun post(message: JsonObject): Boolean = session?.send(message.bytes()) ?: false

    private val usageAsked = java.util.concurrent.ConcurrentHashMap<String, Long>()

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

    suspend fun upload(name: String, mime: String, bytes: ByteArray): String? =
        uploadResult(name, mime, bytes)?.takeIf { it["ok"]?.jsonPrimitive?.contentOrNull == "true" }?.str("blobId")

    suspend fun uploadResult(name: String, mime: String, bytes: ByteArray): JsonObject? {
        val link = session ?: return null
        val uploadId = UUID.randomUUID().toString()
        val answer = scope.async(start = CoroutineStart.UNDISPATCHED) { resultFlow.first { it.str("id") == "blob.put:$uploadId" } }
        for (frame in uploadFrames(uploadId, name, mime, bytes)) if (!link.send(frame.toByteArray())) break
        return withTimeoutOrNull(60_000) { answer.await() } ?: run { answer.cancel(); null }
    }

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

    private fun issue(id: String = UUID.randomUUID().toString(), type: String? = null, make: suspend (LinkSession) -> String?): String {
        val link = session
        if (link != null && machine.state == NodeMachine.State.Up) {
            scope.launch { sendNow(link, id, make) }
        } else {
            val box = deviceFlow.value.kind == dev.kore.link.trust.NodeKind.BOX
            when (BoxAway.way(type, box)) {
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

    private fun card(chatId: String, cardId: String): JsonObject? {
        val chats = snapshotFlow.value?.get("chats") as? JsonArray ?: return null
        val chat = chats.map { it.jsonObject }.firstOrNull { it.str("id") == chatId } ?: return null
        val cards = chat["cards"] as? JsonArray ?: return null
        return cards.map { it.jsonObject }.firstOrNull { it.str("id") == cardId }?.takeIf { it.str("digest") != null }
    }

    private val logAsks = LinkedHashMap<String, String>()

    private fun ownerNamed(name: String?) {
        val node = deviceFlow.value
        if (node.kind != dev.kore.link.trust.NodeKind.BOX) return
        val clean = name?.trim()?.takeIf { it.isNotEmpty() && it.length <= 64 && it.none(Char::isISOControl) } ?: return
        if (clean == node.name) return
        val next = node.copy(name = clean)
        deviceFlow.value = next
        onRecord(next)
    }

    private fun takeRekey(message: JsonObject) {
        val node = deviceFlow.value
        if (node.kind != dev.kore.link.trust.NodeKind.MAC) return
        val link = session ?: return
        val ask = dev.kore.link.trust.Rekey.Ask.fromJson(message) ?: return
        val others = records?.invoke()?.filter { it.id != node.id }.orEmpty()
        when (val verdict = dev.kore.link.trust.Rekey.check(ask, node.id, listOf(node) + others, clock() / 1000)) {
            dev.kore.link.trust.Rekey.Verdict.Already -> link.send(Control.rekeyResult(ask.id, true).bytes())
            dev.kore.link.trust.Rekey.Verdict.Swap -> {
                val next = node.copy(identityKey = ask.handover.newKey, enclaveKey = true, keyChangedAt = clock())
                deviceFlow.value = next
                onRecord(next)
                link.send(Control.rekeyResult(ask.id, true).bytes())
            }
            is dev.kore.link.trust.Rekey.Verdict.Refused -> link.send(Control.rekeyResult(ask.id, false, verdict.why.line).bytes())
        }
    }

    private fun takeServiceAsk(message: JsonObject) {
        val link = session ?: return
        val ask = dev.kore.link.trust.ServiceWire.Ask.fromJson(message) ?: return
        if (ask.approval.machine != deviceFlow.value.id) {
            link.send(dev.kore.link.trust.ServiceWire.answer(ask.id, null, null).bytes())
            return
        }
        serviceAsksFlow.update { asks -> (asks.filter { it.id != ask.id } + ask).takeLast(SERVICE_ASKS) }
    }

    suspend fun allowService(ask: dev.kore.link.trust.ServiceWire.Ask, me: UUID): String? {
        val signer = raiseSigner ?: return "cancelled"
        if (serviceAsksFlow.value.none { it.id == ask.id }) return "gone"
        val link = session ?: return "offline"
        val sig = signer.sign(ask.signed(me).digest) ?: return "cancelled"
        if (session !== link || serviceAsksFlow.value.none { it.id == ask.id }) return "gone"
        val over = scope.async(start = CoroutineStart.UNDISPATCHED) { serviceOvers.first { it.id == ask.id } }
        if (!link.send(dev.kore.link.trust.ServiceWire.answer(ask.id, me, sig).bytes())) {
            over.cancel()
            return "offline"
        }
        serviceAsksFlow.update { asks -> asks.filter { it.id != ask.id } }
        val said = withTimeoutOrNull(SERVICE_ANSWER_MS) { over.await() } ?: run { over.cancel(); return "unanswered" }
        return when (said.ok) {
            false -> REFUSED + (said.line ?: "")
            else -> null
        }
    }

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
                val caps = (message["caps"] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }.orEmpty()
                if (LinkZip.CAP in caps) session?.let { link ->
                    link.send(LinkZip.capsMessage)
                    link.deflateOut()
                }
            }
            "box.named" -> ownerNamed(message.str("name"))
            "policy" -> welcomeFlow.value?.let { w ->
                val policy = (w["policy"] as? JsonObject).orEmpty() + message.filterKeys { it != "t" && it != "seq" }
                welcomeFlow.value = JsonObject(w + ("policy" to JsonObject(policy)))
            }
            "logs.get" -> answerLogs(message)
            dev.kore.link.trust.Rekey.ASK -> takeRekey(message)
            dev.kore.link.trust.ServiceWire.ASK -> takeServiceAsk(message)
            dev.kore.link.trust.ServiceWire.ANSWER -> dev.kore.link.trust.ServiceWire.overOf(message)?.let { over ->
                serviceAsksFlow.update { asks -> asks.filter { it.id != over.id } }
                serviceOvers.tryEmit(over)
            }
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
            "paused" -> if (deviceFlow.value.kind == dev.kore.link.trust.NodeKind.MAC) events.trySend(Internal.Parked)
            "devices.set" -> if (deviceFlow.value.kind == dev.kore.link.trust.NodeKind.MAC) {
                (message["records"] as? JsonArray)?.mapNotNull { (it as? JsonObject)?.let(Device::fromJson) }?.let(onDirectory)
            }
        }
    }

    companion object {
        const val BLOB_MAX = 12 * 1024 * 1024
        const val QUIET_MS = 15_000L
        const val LOG_PIECE = 32 * 1024
        const val PROBE_MS = 5_000L
        const val RESUME_PROBE_MS = 1_000L
        const val RAISE_KEY_MS = 110_000L
        const val SERVICE_ASKS = 8
        const val SERVICE_ANSWER_MS = 20_000L
        const val REFUSED = "refused:"
        const val LEAVE_MS = 2_000L
        const val UPLOAD_CHUNK = 48 * 1024

        const val USAGE_EVERY_MS = 60_000L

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
