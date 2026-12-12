package dev.kore.link.node

import dev.kore.link.net.LinkSession
import dev.kore.link.net.NetFailure
import dev.kore.link.net.Tailnet
import dev.kore.link.net.TailnetNode
import dev.kore.link.trust.Device
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

object MacProbe {
    fun candidates(self: TailnetNode, peers: List<TailnetNode>): List<TailnetNode> = macs(self, peers).filter { it.online }

    fun asleep(self: TailnetNode, peers: List<TailnetNode>): List<TailnetNode> = macs(self, peers).filter { !it.online }

    private fun macs(self: TailnetNode, peers: List<TailnetNode>): List<TailnetNode> = peers.filter {
        it.os.equals("macOS", ignoreCase = true) && it.tags.isEmpty() &&
            it.userId != null && it.userId == self.userId && it.nodeKey != self.nodeKey
    }

    const val EVERY_MS = 2_000L
    const val CLOSED_EVERY_MS = 20_000L
    const val FOR_MS = 600_000L
}

class JoinFlow(
    private val tailnet: Tailnet,
    private val enroll: suspend (TailnetNode, enrolling: () -> Unit) -> LinkSession,
    private val scope: CoroutineScope,
    private val joined: (LinkSession) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val start: suspend () -> Unit = { withContext(io) { tailnet.start() } },
    private val restart: suspend () -> Unit = { withContext(io) { tailnet.stop(); tailnet.start() } },
) {
    sealed class Step {
        data class Join(val failed: Boolean = false) : Step()
        data object Starting : Step()
        data class SigningIn(val url: String) : Step()
        data class Finding(
            val macs: List<String>,
            val stopped: Boolean = false,
            val addClosed: Boolean = false,
            val closedOn: String? = null,
            val asleep: List<String> = emptyList(),
        ) : Step()
        data class Allowing(val mac: String, val self: TailnetNode) : Step()
        data class Denied(val mac: String, val timedOut: Boolean = false) : Step()
        data class NoMac(val login: String?) : Step()
        data class NeedsApproval(val nodeKey: String?) : Step()
        data class Joined(val mac: Device) : Step()
    }

    private val stepFlow = MutableStateFlow<Step>(Step.Join())
    val step: StateFlow<Step> = stepFlow.asStateFlow()
    private val offlineFlow = MutableStateFlow(false)
    val offline: StateFlow<Boolean> = offlineFlow.asStateFlow()
    val tab = SignInTab()
    @Volatile private var visible = false
    private var job: Job? = null
    @Volatile private var reauth = false

    @Synchronized fun visible(on: Boolean) {
        visible = on
        if (on) follow() else if (!signingIn(stepFlow.value)) halt()
    }

    @Synchronized fun begin() {
        reauth = false
        launchSignIn()
    }

    @Synchronized fun signInAgain() {
        reauth = true
        launchSignIn()
    }

    private fun launchSignIn() {
        halt()
        tab.reset()
        offlineFlow.value = false
        stepFlow.value = Step.Starting
        job = scope.launch {
            try {
                start()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                stepFlow.value = Step.Join(failed = true)
                return@launch
            }
            run()
        }
    }

    @Synchronized fun again() {
        reauth = false
        halt()
        stepFlow.value = Step.Finding(emptyList())
        if (visible) follow()
    }

    @Synchronized fun cancel() {
        halt()
        tab.reset()
        offlineFlow.value = false
        stepFlow.value = Step.Join()
    }

    private fun follow() {
        val s = stepFlow.value
        if (job?.isActive != true && s !is Step.Join && s !is Step.Joined && s !is Step.Denied) job = scope.launch { run() }
    }

    private fun halt() {
        job?.cancel()
        job = null
    }

    private suspend fun run() {
        while (true) {
            if (!signedIn()) return
            if (reauth) {
                stepFlow.value = Step.Finding(emptyList())
                return
            }
            if (!visible) {
                if (signingIn(stepFlow.value)) stepFlow.value = Step.Finding(emptyList())
                return
            }
            if (knock()) return
        }
    }

    private suspend fun signedIn(): Boolean {
        var away: Long? = null
        var noUrl = 0
        while (true) {
            if (!visible) {
                if (!signingIn(stepFlow.value)) return false
                val now = clock()
                val since = away ?: now.also { away = it }
                if (now - since >= AWAY_MS) {
                    tab.reset()
                    offlineFlow.value = false
                    stepFlow.value = Step.Join()
                    return false
                }
            } else {
                away = null
            }
            when (withContext(io) { tailnet.state() }) {
                Tailnet.RUNNING -> {
                    offlineFlow.value = false
                    return true
                }
                Tailnet.NEEDS_LOGIN -> {
                    val url = withContext(io) { tailnet.authUrl() }?.takeIf { it.isNotEmpty() }
                    if (url != null) {
                        noUrl = 0
                        if ((stepFlow.value as? Step.SigningIn)?.url != url) stepFlow.value = Step.SigningIn(url)
                    } else if (++noUrl == NO_URL_RESTART) {
                        runCatching { restart() }
                    }
                }
                Tailnet.NEEDS_MACHINE_AUTH -> stepFlow.value = Step.NeedsApproval(withContext(io) { tailnet.self() }?.nodeKey)
            }
            offlineFlow.value = !withContext(io) { tailnet.online() }
            delay(STATE_EVERY_MS)
        }
    }

    private sealed class Answer(val mac: TailnetNode) {
        class Welcome(mac: TailnetNode, val link: LinkSession) : Answer(mac)
        class Closed(mac: TailnetNode) : Answer(mac)
        class No(mac: TailnetNode, val timedOut: Boolean) : Answer(mac)
        class Missed(mac: TailnetNode) : Answer(mac)
    }

    private suspend fun knock(): Boolean {
        val started = clock()
        stepFlow.value = Step.Finding(emptyList())
        val next = HashMap<String, Long>()
        var closedOn: String? = null
        while (visible && clock() - started < MacProbe.FOR_MS) {
            val self = withContext(io) { tailnet.self() } ?: return false
            val peers = withContext(io) { tailnet.peers() }
            val macs = MacProbe.candidates(self, peers)
            val asleep = MacProbe.asleep(self, peers).map { it.shortName }
            (stepFlow.value as? Step.Finding)?.let { stepFlow.value = it.copy(macs = macs.map { m -> m.shortName }, asleep = asleep) }
            val now = clock()
            val due = macs.filter { (next[it.nodeKey] ?: 0L) <= now }
            val answers = askAll(due, self)
            answers.filterIsInstance<Answer.Welcome>().firstOrNull()?.let { w ->
                val record = w.link.peer.record
                joined(w.link)
                stepFlow.value = Step.Joined(record)
                return true
            }
            answers.filterIsInstance<Answer.No>().firstOrNull()?.let { no ->
                stepFlow.value = Step.Denied(no.mac.shortName, timedOut = no.timedOut)
                return true
            }
            for (a in answers) next[a.mac.nodeKey] = clock() + if (a is Answer.Closed) MacProbe.CLOSED_EVERY_MS else MacProbe.EVERY_MS
            answers.filterIsInstance<Answer.Closed>().firstOrNull()?.let { closedOn = it.mac.shortName }
            if (closedOn != null) (stepFlow.value as? Step.Finding)?.let { stepFlow.value = it.copy(addClosed = true, closedOn = closedOn) }
            val wake = (macs.mapNotNull { next[it.nodeKey] }.minOrNull() ?: (clock() + MacProbe.EVERY_MS)) - clock()
            delay(wake.coerceIn(MacProbe.EVERY_MS / 4, MacProbe.CLOSED_EVERY_MS))
        }
        if (!visible) return true
        val self = withContext(io) { tailnet.self() }
        val peers = if (self != null) withContext(io) { tailnet.peers() } else emptyList()
        val any = self != null && (MacProbe.candidates(self, peers).isNotEmpty() || MacProbe.asleep(self, peers).isNotEmpty())
        stepFlow.value = if (any) ((stepFlow.value as? Step.Finding) ?: Step.Finding(emptyList())).copy(stopped = true) else Step.NoMac(self?.login)
        return true
    }

    private suspend fun askAll(macs: List<TailnetNode>, self: TailnetNode): List<Answer> {
        if (macs.isEmpty()) return emptyList()
        val winner = java.util.concurrent.atomic.AtomicReference<LinkSession?>(null)
        val out = java.util.Collections.synchronizedList(ArrayList<Answer>())
        kotlinx.coroutines.coroutineScope {
            val done = kotlinx.coroutines.channels.Channel<Answer>(kotlinx.coroutines.channels.Channel.UNLIMITED)
            val jobs = macs.map { mac ->
                launch {
                    var heard = false
                    val answer = try {
                        val link = enroll(mac) {
                            heard = true
                            stepFlow.value = Step.Allowing(mac.shortName, self)
                        }
                        if (winner.compareAndSet(null, link)) Answer.Welcome(mac, link) else { link.close(); Answer.Missed(mac) }
                    } catch (e: NetFailure) {
                        val reason = dev.kore.link.net.NetControl.Companion.Reason
                        when {
                            e.reason == "bye ${reason.UNKNOWN}" -> Answer.Closed(mac)
                            heard || e.reason.startsWith("bye ") -> Answer.No(mac, timedOut = e.reason == "bye ${reason.TIMEOUT}")
                            else -> Answer.Missed(mac)
                        }
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Answer.Missed(mac)
                    }
                    done.send(answer)
                }
            }
            repeat(macs.size) {
                val a = done.receive()
                out += a
                if (a is Answer.Welcome) {
                    jobs.forEach { it.cancel() }
                    return@coroutineScope
                }
            }
        }
        if (out.none { it is Answer.Welcome } && stepFlow.value is Step.Allowing && out.none { it is Answer.No }) {
            stepFlow.value = Step.Finding(macs.map { it.shortName })
        }
        return out.toList()
    }

    companion object {
        const val STATE_EVERY_MS = 1_000L
        const val AWAY_MS = 10 * 60_000L
        const val NO_URL_RESTART = 3

        fun label(s: Step): String = when (s) {
            is Step.Join -> if (s.failed) "join-failed" else "join"
            Step.Starting -> "starting"
            is Step.SigningIn -> "signing-in"
            is Step.Finding -> if (s.stopped) "finding-stopped" else if (s.addClosed) "finding-closed" else "finding"
            is Step.Allowing -> "allowing"
            is Step.Denied -> if (s.timedOut) "timed-out" else "denied"
            is Step.NoMac -> "no-mac"
            is Step.NeedsApproval -> "needs-approval"
            is Step.Joined -> "joined"
        }

        fun signingIn(s: Step): Boolean = s is Step.Starting || s is Step.SigningIn || s is Step.NeedsApproval
    }
}

class SignInTab {
    private var opened: String? = null

    @Synchronized fun toOpen(s: JoinFlow.Step): String? = when (s) {
        is JoinFlow.Step.SigningIn -> if (opened == s.url) null else s.url.also { opened = it }
        else -> {
            opened = null
            null
        }
    }

    @Synchronized fun reset() {
        opened = null
    }
}
