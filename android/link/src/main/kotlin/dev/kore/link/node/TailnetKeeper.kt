package dev.kore.link.node

import dev.kore.link.net.Tailnet
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

// Stopping tsnet mid sign-in loses its in-memory pending node key and the sign-in loops.
class TailnetKeeper(
    private val tailnet: Tailnet,
    val switch: TailnetSwitch,
    private val join: JoinFlow,
    private val scope: CoroutineScope,
    private val settings: () -> Settings,
    private val onUp: (signedIn: Boolean) -> Unit,
    private val onDown: () -> Unit,
    private val onTrouble: (Exception) -> Unit = {},
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val realtime: () -> Long = { System.nanoTime() / 1_000_000 },
    private val keep: () -> Boolean = { false },
) {
    data class Settings(val networkOn: Boolean, val joined: Boolean)

    @Volatile var running = false
        private set
    private var onScreen = false
    private var settle: Job? = null
    @Volatile var lingering = false
        private set
    private var linger: Job? = null

    init {
        scope.launch { join.step.collect { apply() } }
    }

    @Synchronized fun onScreen(on: Boolean) {
        onScreen = on
        linger?.cancel()
        linger = null
        lingering = !on && running && settings().joined
        if (lingering) {
            val since = realtime()
            linger = scope.launch {
                while (true) {
                    val held = realtime() - since
                    if (held >= LINGER_CAP_MS || (held >= LINGER_MS && !keep())) break
                    delay(minOf(LINGER_CHECK_MS, if (held < LINGER_MS) LINGER_MS - held else LINGER_CHECK_MS))
                }
                synchronized(this@TailnetKeeper) {
                    if (!isActive) return@launch
                    lingering = false
                    linger = null
                    apply()
                }
            }
        }
        apply()
    }

    @Synchronized fun apply() {
        val want = wants(settings(), join.step.value, onScreen || lingering)
        if (want == running) return
        running = want
        settle?.cancel()
        if (want) {
            switch.want(true)
            settle = scope.launch {
                var wait = RETRY_MS
                while (true) {
                    try {
                        switch.settle()
                        break
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        onTrouble(e)
                        delay(wait)
                        wait = minOf(wait * 2, RETRY_CAP_MS)
                    }
                }
                var waited = 0L
                while (running && waited < UP_WAIT_MS) {
                    when (withContext(io) { tailnet.state() }) {
                        Tailnet.RUNNING -> break
                        Tailnet.NEEDS_LOGIN -> return@launch onUp(false)
                    }
                    delay(POLL_MS)
                    waited += POLL_MS
                }
                if (running) onUp(true)
            }
        } else {
            onDown()
            settle = scope.launch {
                delay(BYE_MS)
                switch.want(false)
                runCatching { switch.settle() }
            }
        }
    }

    suspend fun up() {
        apply()
        switch.settle()
        check(switch.up) { "tailnet: not wanted up" }
    }

    @Synchronized fun leave(): Job {
        running = false
        linger?.cancel()
        linger = null
        lingering = false
        settle?.cancel()
        onDown()
        switch.want(false)
        return scope.launch { switch.logout() }
    }

    companion object {
        const val POLL_MS = 250L
        const val UP_WAIT_MS = 30_000L
        const val RETRY_MS = 2_000L
        const val RETRY_CAP_MS = 60_000L
        const val BYE_MS = 500L
        const val LINGER_MS = 5 * 60_000L
        const val LINGER_CAP_MS = 20 * 60_000L
        const val LINGER_CHECK_MS = 60_000L

        fun wants(s: Settings, step: JoinFlow.Step, onScreen: Boolean): Boolean {
            val signingIn = JoinFlow.signingIn(step)
            val joining = step !is JoinFlow.Step.Join
            return s.networkOn && (s.joined || joining) && (onScreen || signingIn)
        }
    }
}
