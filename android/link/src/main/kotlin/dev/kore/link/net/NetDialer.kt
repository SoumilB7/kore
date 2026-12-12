package dev.kore.link.net

import dev.kore.link.node.NetResume
import dev.kore.link.node.NodeDialer
import dev.kore.link.node.PeerOffline
import dev.kore.link.trust.Binding
import dev.kore.link.trust.Device
import dev.kore.link.trust.IdentitySigner
import dev.kore.link.trust.NodeKind
import java.util.UUID
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class PhoneIdentity(
    val device: UUID,
    val signer: IdentitySigner,
    val name: String,
    val model: String,
    val raiseKey: ByteArray?,
)

class NetDialer(
    private val tailnet: Tailnet,
    private val identity: () -> PhoneIdentity,
    private val scope: CoroutineScope,
    private val clock: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) : NodeDialer {
    override suspend fun dial(device: Device, resume: NetResume?, enrolling: () -> Unit): LinkSession {
        val peers = withContext(io) { tailnet.peers() }
        val peer = known(device, peers)
        if ((device.kind == NodeKind.MAC || device.kind == NodeKind.BOX) && (peer == null || !peer.online)) {
            val self = withContext(io) { tailnet.self() }
            val moved = if (device.kind == NodeKind.MAC) movedMacs(device, peers, self) else movedBoxes(device, peers, self)
            for (moved in moved) {
                try {
                    return open(moved.address, device, resume, null, enrolling)
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: NetFailure) {
                    if (e.reason.startsWith("bye ") || e.reason == NetControl.Companion.Reason.KEY_CHANGED) throw e
                } catch (e: Exception) {
                }
            }
        }
        val address = peer?.address ?: device.fqdn.trimEnd('.').ifEmpty { throw PeerOffline() }
        val listedOffline = peer != null && !peer.online
        return try {
            open(address, device, resume, null, enrolling)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: NetFailure) {
            throw e
        } catch (e: Exception) {
            if (listedOffline) throw PeerOffline() else throw e
        }
    }

    suspend fun enroll(mac: TailnetNode, enrolling: () -> Unit): LinkSession {
        val me = identity()
        val enroll = NetControl.Enroll(name = me.name, identityKey = me.signer.publicKey, model = me.model, kind = "phone", raiseKey = me.raiseKey)
        return open(mac.address, null, null, enroll, enrolling, NetClientSession.ENROLL_WINDOW_MS)
    }

    private suspend fun open(
        address: String,
        record: Device?,
        resume: NetResume?,
        enroll: NetControl.Enroll?,
        enrolling: () -> Unit,
        windowMs: Long = NetClientSession.CLIENT_WINDOW_MS,
    ): LinkSession {
        val self = withContext(io) { tailnet.self() } ?: throw NetFailure("signedOut")
        val conn = withContext(io) { tailnet.dial(address, Tailnet.PORT, DIAL_MS) }
        val who = withContext(io) { tailnet.whois(address) }
        if (who == null) {
            conn.close()
            throw NetFailure("whois")
        }
        val sameUser = who.userId != null && who.userId == self.userId && who.tags.isEmpty()
        val me = identity()
        val session = NetClientSession(
            local = NetLocal(me.device, self.nodeKey, me.signer),
            route = Binding.TAILNET,
            peer = NetPeerFacts(who.nodeKey, sameUser),
            expected = record?.id,
            record = record,
            ticket = resume?.ticket,
            cursors = resume?.cursors,
            enroll = enroll,
            commandLists = resume?.commandLists,
            linkCaps = listOf(LinkZip.CAP, LAYOUT_CAP),
        )
        return NetConnection(conn, session, scope, clock, io).handshake(windowMs) { if (enroll != null) enrolling() }
    }

    companion object {
        const val LAYOUT_CAP = "layout-authority"
        const val DIAL_MS = 20_000L
        const val MOVED_TRIES = 4

        fun known(device: Device, peers: List<TailnetNode>): TailnetNode? =
            peers.filter { it.nodeKey in device.nodeKeys }.let { mine -> mine.firstOrNull { it.online } ?: mine.firstOrNull() }
                ?: peers.firstOrNull { device.fqdn.isNotEmpty() && it.dnsName.trimEnd('.') == device.fqdn.trimEnd('.') }

        fun movedMacs(device: Device, peers: List<TailnetNode>, self: TailnetNode?): List<TailnetNode> {
            val user = self?.userId ?: return emptyList()
            val name = device.fqdn.trimEnd('.').substringBefore('.')
            return peers
                .filter { it.os == "macOS" && it.online && it.tags.isEmpty() && it.userId == user && it.nodeKey !in device.nodeKeys && it.nodeKey != self.nodeKey }
                .sortedWith(compareBy({ it.shortName != name && !it.shortName.startsWith("$name-") }, { it.dnsName }))
                .take(MOVED_TRIES)
        }

        fun movedBoxes(device: Device, peers: List<TailnetNode>, self: TailnetNode?): List<TailnetNode> {
            val user = self?.userId ?: return emptyList()
            val names = listOf(device.name, device.fqdn.trimEnd('.').substringBefore('.'))
                .map { it.lowercase().substringBefore('.') }.filter { it.isNotEmpty() }.distinct()
            if (names.isEmpty()) return emptyList()
            return peers
                .filter { it.online && it.tags.isEmpty() && it.userId == user && it.os != "android" && it.nodeKey !in device.nodeKeys && it.nodeKey != self.nodeKey }
                .filter { namedAfter(it.hostName.lowercase(), names) }
                .take(MOVED_TRIES)
        }

        fun namedAfter(host: String, names: List<String>): Boolean = names.any { name ->
            listOf(name, "$name-kore").any { base -> host == base || (host.startsWith("$base-") && (host.removePrefix("$base-").toIntOrNull() ?: 0) > 0) }
        }
    }
}
