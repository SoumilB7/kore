package dev.kore.link.node

import kotlin.random.Random

class NodeMachine(private val random: Random = Random.Default, private val box: Boolean = false) {
    enum class AwayWhy { ASLEEP, OFFLINE, OFF, UNREACHABLE, WAITING, NET_OFF, UNREADABLE }

    sealed class State {
        data object Idle : State()
        data object Connecting : State()
        data object AwaitingAllow : State()
        data object Up : State()
        data class Away(val why: AwayWhy, val at: Long?, val lastSeen: Long?, val attempt: Int = 0) : State()
        data class Denied(val reason: String) : State()
        data object Removed : State()
        data object SignedOut : State()
    }

    sealed class Event {
        data object Start : Event()
        data object Stop : Event()
        data object Enrolling : Event()
        data object Connected : Event()
        data object Failed : Event()
        data class Ended(val reason: String?) : Event()
        data object PeerOffline : Event()
        data object PeerOnline : Event()
        data object Trigger : Event()
        data object SignedOut : Event()
        data object SignedIn : Event()
        data object Allowed : Event()
        data object Tick : Event()
        data class Screen(val on: Boolean) : Event()
    }

    var state: State = State.Idle
        private set
    private var attempt = 0
    private var quick: Int? = null
    private var lastSeen: Long? = null
    private var onScreen = true
    private var netOff = false

    fun on(event: Event, now: Long): State {
        val s = state
        state = when (event) {
            Event.Start -> if (s is State.Idle) connecting(reset = true) else s
            Event.Stop -> State.Idle
            Event.Enrolling -> if (s is State.Connecting) State.AwaitingAllow else s
            Event.Connected -> {
                attempt = 0
                quick = null
                netOff = false
                lastSeen = now
                State.Up
            }
            Event.Failed -> when {
                s !is State.Connecting && s !is State.AwaitingAllow -> s
                netOff -> slowly(now, AwayWhy.NET_OFF)
                else -> backoff(now, AwayWhy.UNREACHABLE)
            }
            is Event.Ended -> if (s.passive) s else ended(event.reason, now)
            Event.PeerOffline -> when (s) {
                is State.Connecting, is State.Away -> backoff(now, AwayWhy.OFFLINE)
                else -> s
            }
            Event.PeerOnline -> if (s is State.Away) connecting(reset = true) else s
            Event.Trigger -> when (s) {
                is State.Away, is State.Denied -> connecting(reset = true)
                else -> s
            }
            Event.SignedOut -> if (s is State.Idle || s is State.Removed) s else State.SignedOut
            Event.SignedIn -> if (s is State.SignedOut) connecting(reset = true) else s
            Event.Allowed -> when (s) {
                is State.Removed, is State.Denied, is State.Away, is State.SignedOut -> connecting(reset = true)
                else -> s
            }
            Event.Tick -> if (s is State.Away && s.at != null && now >= s.at) connecting(reset = false) else s
            is Event.Screen -> {
                onScreen = event.on
                s
            }
        }
        (state as? State.Away)?.let { if (!onScreen && it.at != null) state = it.copy(at = null) }
        return state
    }

    val wakeAt: Long? get() = (state as? State.Away)?.at

    private val State.passive: Boolean get() = this is State.Idle || this is State.Removed || this is State.SignedOut

    private fun ended(reason: String?, now: Long): State {
        netOff = reason == "off"
        return endedFor(reason, now)
    }

    private fun endedFor(reason: String?, now: Long): State = when (reason) {
        "revoked" -> State.Removed
        "unknown" -> if (box) waiting(now) else State.Removed
        "refused", "proof" -> State.Denied(reason)
        "key-changed", "bye key-changed" -> State.Denied("key-changed")
        "off" -> slowly(now, AwayWhy.NET_OFF)
        "paused" -> State.Away(AwayWhy.OFF, null, lastSeen)
        "stale" -> connecting(reset = true)
        "unreadable" -> backoff(now, AwayWhy.UNREADABLE)
        "online" -> connecting(reset = true)
        "rekeyed" -> connecting(reset = true)
        "sleep" -> State.Away(AwayWhy.ASLEEP, now + jitter(CAP_MS), lastSeen)
        "quit" -> State.Away(AwayWhy.UNREACHABLE, now + jitter(CAP_MS), lastSeen)
        "restart" -> {
            attempt = 0
            quick = 0
            backoff(now, AwayWhy.UNREACHABLE)
        }
        "abandoned" -> connecting(reset = true)
        else -> if (state is State.AwaitingAllow && reason == null) State.Denied("closed") else backoff(now, AwayWhy.UNREACHABLE)
    }

    private fun connecting(reset: Boolean): State {
        if (reset) attempt = 0
        return State.Connecting
    }

    private fun backoff(now: Long, why: AwayWhy, cap: Long = CAP_MS): State {
        quick?.let { i ->
            if (i < RESTART_MS.size) {
                quick = i + 1
                return State.Away(why, now + RESTART_MS[i], lastSeen, attempt)
            }
            quick = null
        }
        val base = minOf(cap.toDouble(), 1000.0 * (1L shl minOf(attempt, 16)))
        attempt += 1
        return State.Away(why, now + jitter(base.toLong()), lastSeen, attempt)
    }

    private fun waiting(now: Long): State = slowly(now, AwayWhy.WAITING)

    private fun slowly(now: Long, why: AwayWhy): State =
        if (onScreen) backoff(now, why, WAITING_CAP_MS) else State.Away(why, null, lastSeen, attempt)

    private fun jitter(ms: Long): Long = (ms * (0.8 + 0.4 * random.nextDouble())).toLong()

    companion object {
        fun label(why: AwayWhy): String = when (why) {
            AwayWhy.ASLEEP -> "asleep"
            AwayWhy.OFFLINE -> "offline"
            AwayWhy.OFF -> "taken-offline"
            AwayWhy.UNREACHABLE -> "unreachable"
            AwayWhy.WAITING -> "waiting"
            AwayWhy.NET_OFF -> "net-off"
            AwayWhy.UNREADABLE -> "unreadable"
        }

        fun label(s: State): String = when (s) {
            State.Idle -> "idle"
            State.Connecting -> "connecting"
            State.AwaitingAllow -> "allowing"
            State.Up -> "up"
            is State.Away -> "away"
            is State.Denied -> "denied"
            State.Removed -> "removed"
            State.SignedOut -> "signed-out"
        }
        const val CAP_MS = 300_000L
        const val WAITING_CAP_MS = 60_000L
        val RESTART_MS = longArrayOf(1_000L, 2_000L, 5_000L)
    }
}
