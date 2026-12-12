package dev.kore.link.node

import dev.kore.link.net.NetDialer
import dev.kore.link.net.Tailnet
import dev.kore.link.trust.NodeKind
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

class PeerWatch(
    private val tailnet: Tailnet,
    private val scope: CoroutineScope,
    private val nodes: () -> List<NodeClient>,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val waitMs: Long = WAIT_MS,
) {
    @Volatile private var job: Job? = null

    fun kick() {
        synchronized(this) {
            if (job?.isActive == true || waiting().isEmpty()) return
            job = scope.launch(io) { watch() }
        }
    }

    fun stop() {
        synchronized(this) {
            job?.cancel()
            job = null
        }
    }

    fun follow(list: StateFlow<List<NodeClient>>): Job = scope.launch {
        list.collectLatest { clients ->
            if (clients.isEmpty()) return@collectLatest
            merge(*clients.map { it.state }.toTypedArray()).collect { kick() }
        }
    }

    private fun waiting() = nodes().filter { waits(it.state.value) }

    private suspend fun watch() {
        var known = tailnet.onlinePeers()
        while (currentCoroutineContext().isActive) {
            if (waiting().isEmpty()) return
            val next = tailnet.waitPeers(known, waitMs) ?: return
            val came = keys(next) - keys(known)
            known = next
            if (came.isNotEmpty()) cameOnline(came)
        }
    }

    internal fun cameOnline(came: Set<String>) {
        val targets = waiting()
        if (targets.isEmpty()) return
        val fresh by lazy { tailnet.peers().filter { it.nodeKey in came } }
        val self by lazy { tailnet.self() }
        for (node in targets) {
            val d = node.device.value
            val hit = d.nodeKeys.any { it in came } || when (d.kind) {
                NodeKind.BOX -> NetDialer.movedBoxes(d, fresh, self).isNotEmpty()
                NodeKind.MAC -> NetDialer.movedMacs(d, fresh, self).isNotEmpty()
                else -> false
            }
            if (hit) node.post(NodeMachine.Event.PeerOnline)
        }
    }

    companion object {
        const val WAIT_MS = 60_000L

        fun waits(s: NodeMachine.State) =
            s is NodeMachine.State.Away && s.why != NodeMachine.AwayWhy.OFF && s.why != NodeMachine.AwayWhy.NET_OFF

        fun keys(set: String): Set<String> = set.split(',').filter { it.isNotEmpty() }.toSet()
    }
}
