package dev.kore.phone

class Away(private val hideChats: () -> Unit) {
    private var shown = 0
    var picking = false
    val anyShown: Boolean get() = shown > 0

    fun started(): Boolean {
        if (shown++ != 0) return false
        picking = false
        return true
    }

    fun stopped(): Long? {
        shown = maxOf(0, shown - 1)
        if (shown != 0) return null
        hideChats()
        return if (picking) PICK_GRACE_MS else OFF_SCREEN_GRACE_MS
    }

    companion object {
        const val OFF_SCREEN_GRACE_MS = 5_000L
        const val PICK_GRACE_MS = 120_000L
    }
}
