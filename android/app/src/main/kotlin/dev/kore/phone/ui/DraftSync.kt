package dev.kore.phone.ui

class DraftSync(private val send: (String) -> Unit, private val show: (String) -> Unit) {
    var text = ""
        private set
    private var said: String? = null
    private var seenRev: Int? = null
    private var seenText: String? = null
    private var editedAt = Long.MIN_VALUE / 2
    private var sayAt: Long? = null
    private val recent = ArrayDeque<String>()
    private var held: String? = null

    val due: Long?
        get() = listOfNotNull(sayAt, held?.let { editedAt + QUIET_MS }).minOrNull()

    fun edited(text: String, now: Long) {
        this.text = text
        editedAt = now
        held = null
        sayAt = now + SETTLE_MS
    }

    fun tick(now: Long) {
        sayAt?.let { if (now >= it) flush(now) }
        val waiting = held
        if (waiting != null && sayAt == null && now - editedAt >= QUIET_MS) {
            held = null
            take(waiting)
        }
    }

    fun flush(now: Long) {
        sayAt ?: return
        sayAt = null
        editedAt = now
        if (text == said) return
        say(text)
    }

    fun sent(now: Long) {
        text = ""
        sayAt = null
        held = null
        editedAt = now
        if (!said.isNullOrEmpty()) say("")
    }

    fun remote(text: String?, rev: Int?, now: Long) {
        if (text == null) return
        val moved = if (rev != null) rev != seenRev else text != seenText
        seenRev = rev
        seenText = text
        if (!moved) return
        if (text == said) {
            recent.clear()
            return
        }
        if (text in recent) return
        if (sayAt != null || now - editedAt < QUIET_MS) {
            held = text
            return
        }
        take(text)
    }

    private fun take(remote: String) {
        said = remote
        if (remote == text) return
        text = remote
        show(remote)
    }

    private fun say(value: String) {
        held = null
        said = value
        recent.addLast(value)
        while (recent.size > RECENT_MAX) recent.removeFirst()
        send(value)
    }

    companion object {
        const val SETTLE_MS = 2_000L
        const val QUIET_MS = 2_000L
        private const val RECENT_MAX = 8
    }
}
