package dev.kore.link.net

import dev.kore.link.trust.Binding
import dev.kore.link.trust.Device
import dev.kore.link.trust.IdentityProof
import dev.kore.link.trust.IdentitySigner
import dev.kore.link.trust.NodeKind
import dev.kore.link.trust.secureRandom
import java.util.UUID
import kotlinx.serialization.json.JsonObject

class NetLocal(val device: UUID,  val nodeKey: String, val signer: IdentitySigner)

class NetPeerFacts(val nodeKey: String,  val sameUser: Boolean)

class NetClientSession(
    private val local: NetLocal,
    private val route: String,
    private val peer: NetPeerFacts,
    private val expected: UUID?,
    private val record: Device?,
    private val service: String = "link",
    private val ticket: ByteArray? = null,
    private val cursors: JsonObject? = null,
    private val enroll: NetControl.Enroll? = null,
    private val linkCaps: List<String>? = null,
    private val credit: Long = INITIAL_CREDIT,
    private val random: (Int) -> ByteArray = ::secureRandom,
    private val commandLists: List<String>? = null,
) {
    sealed class State {
        data object Handshaking : State()
        data object HelloSent : State()
        data class Established(val peer: Established.Peer) : State() {
            class Peer(val record: Device, val abilities: List<String>, val resumed: Boolean, val ticket: ByteArray, val devicesRev: Int?, val directory: List<JsonObject>?)
        }
        data class Closed(val reason: String) : State()
    }

    var state: State = State.Handshaking
        private set
    var binding: Binding? = null
        private set
    var server: UUID? = expected
        private set
    private val decoder = NetFrameDecoder(preAuth = true)
    private var lastPing = 0L
    var lastPong = 0L
        private set
    private val scheduler = NetScheduler(0)

    val isClosed: Boolean get() = state is State.Closed
    val established: State.Established? get() = state as? State.Established

    fun receive(bytes: ByteArray, length: Int = bytes.size): List<NetMessage> {
        if (isClosed) return emptyList()
        val messages = try {
            decoder.feed(bytes, 0, length)
        } catch (e: NetFrameError) {
            fail(NetControl.Companion.Reason.LIMIT)
            return emptyList()
        }
        val inbox = ArrayList<NetMessage>()
        for (m in messages) {
            if (isClosed) break
            if (m.stream == NetFrame.CONTROL_STREAM) control(m.payload)
            else if (state is State.Established) inbox += m
            else fail(NetControl.Companion.Reason.PROTOCOL)
        }
        if (state is State.Established) {
            val owed = decoder.takeStreamBytes()
            if (owed > 0) queueControl(NetControl.Credit(owed))
        }
        return inbox
    }

    fun send(payload: ByteArray, queue: NetFrame.Queue, stream: Long) {
        check(state is State.Established) { "not established" }
        require(stream != NetFrame.CONTROL_STREAM) { "control stream" }
        require(payload.size <= NetFrame.MAX_MESSAGE) { "too long" }
        require(!scheduler.busy(stream, queue)) { "stream on the other queue" }
        scheduler.enqueue(payload, queue, stream)
    }

    fun ping(): Long? {
        if (state !is State.Established) return null
        lastPing += 1
        queueControl(NetControl.Ping(lastPing))
        return lastPing
    }

    fun nextFrame(): ByteArray? = scheduler.next()?.encoded()

    val wantsWrite: Boolean get() = !scheduler.isEmpty
    val backlog: Long get() = scheduler.queuedBytes

    fun close(reason: String) = fail(reason)

    fun ended(reason: String) {
        if (!isClosed) state = State.Closed(reason)
    }

    private fun queueControl(message: NetControl) = scheduler.enqueue(message.encoded(), NetFrame.Queue.INTERACTIVE, NetFrame.CONTROL_STREAM)

    private fun fail(reason: String) {
        if (isClosed) return
        queueControl(NetControl.Bye(reason))
        state = State.Closed(reason)
    }

    private fun control(payload: ByteArray) {
        val message = runCatching { NetControl.decode(payload) }.getOrElse { return fail(NetControl.Companion.Reason.PROTOCOL) }
        if (message is NetControl.Bye) {
            state = State.Closed("bye ${message.reason}")
            return
        }
        when {
            state == State.Handshaking && message is NetControl.Challenge -> challenge(message)
            state == State.HelloSent && message is NetControl.Welcome -> welcome(message)
            state is State.Established && message is NetControl.Credit -> scheduler.grant(message.n)
            state is State.Established && message is NetControl.Ping -> queueControl(NetControl.Pong(message.n))
            state is State.Established && message is NetControl.Pong -> lastPong = maxOf(lastPong, message.n)
            else -> fail(NetControl.Companion.Reason.PROTOCOL)
        }
    }

    private fun challenge(c: NetControl.Challenge) {
        if (c.v != NetControl.VERSION) return fail(NetControl.Companion.Reason.VERSION)
        if (c.route != route || (expected != null && c.device != expected)) return fail(NetControl.Companion.Reason.PROOF)
        if (record == null && enroll == null) return fail(NetControl.Companion.Reason.UNKNOWN)
        if (record != null && record.id != c.device) return fail(NetControl.Companion.Reason.PROOF)
        server = c.device
        val nonceC = random(Binding.NONCE_SIZE)
        val b = runCatching { Binding(route, c.nonce, nonceC, local.device, c.device, local.nodeKey, peer.nodeKey) }.getOrElse { return fail(NetControl.Companion.Reason.PROOF) }
        val sig = runCatching { IdentityProof.sign(b, local.signer) }.getOrElse { return fail(NetControl.Companion.Reason.PROOF) }
        binding = b
        queueControl(NetControl.Hello(service, local.device, nonceC, sig, credit, ticket, enroll, commandLists = commandLists, linkCaps = linkCaps))
        decoder.preAuth = false
        state = State.HelloSent
    }

    private fun welcome(w: NetControl.Welcome) {
        val b = binding ?: return fail(NetControl.Companion.Reason.PROTOCOL)
        val server = b.deviceS
        if (w.v != NetControl.VERSION) return fail(NetControl.Companion.Reason.VERSION)
        val known = record ?: w.directory?.mapNotNull(Device::fromJson)?.firstOrNull { it.id == server }
            ?: return fail(NetControl.Companion.Reason.PROOF)
        if (record == null && known.kind != NodeKind.MAC) return fail(NetControl.Companion.Reason.PROOF)
        if (known.id != server) return fail(NetControl.Companion.Reason.PROOF)
        if (!IdentityProof.verify(w.sig, b.digest, known.identityKey)) {
            return fail(if (record != null && known.kind == NodeKind.MAC) NetControl.Companion.Reason.KEY_CHANGED else NetControl.Companion.Reason.PROOF)
        }
        val pinned = when {
            peer.nodeKey in known.nodeKeys -> known
            peer.sameUser -> known.withNodeKey(peer.nodeKey)
            else -> return fail(NetControl.Companion.Reason.PROOF)
        }
        if (w.credit !in 1..MAX_CREDIT) return fail(NetControl.Companion.Reason.PROTOCOL)
        scheduler.grant(w.credit)
        state = State.Established(State.Established.Peer(pinned, w.abilities, w.resumed, w.ticket, w.devicesRev, w.directory))
        if (cursors != null && cursors.isNotEmpty()) queueControl(NetControl.Resume(cursors))
    }

    companion object {
        const val INITIAL_CREDIT = 512L shl 10
        const val MAX_CREDIT = 64L shl 20
        const val CLIENT_WINDOW_MS = 20_000L
        const val ENROLL_WINDOW_MS = 120_000L
    }
}
