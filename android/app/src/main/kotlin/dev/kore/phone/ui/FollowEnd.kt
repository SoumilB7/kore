package dev.kore.phone.ui

class FollowEnd(private val near: Int) {
    var following = true
        private set
    var unseen = false
        private set
    private var finger = false
    var picking = false
        private set
    val holding: Boolean get() = finger || picking
    private var own = false
    private var seenGap = 0

    val jump: Boolean get() = !following && unseen

    fun touched() { finger = true }

    fun picked(on: Boolean) { picking = on }

    fun ownChange() { own = true }

    fun scrolled(gap: Int) {
        seenGap = gap
        if (!finger) return
        following = gap <= near
        if (following) unseen = false
    }

    fun released(gap: Int): Boolean {
        if (!finger) return false
        scrolled(gap)
        finger = false
        return !picking && following && gap > 0
    }

    fun cameBelow() { if (!following) unseen = true }

    fun laidOut(gap: Int, resized: Boolean = false): Boolean {
        if (!following && !resized && !own && gap > seenGap) unseen = true
        own = false
        seenGap = gap
        if (holding) return false
        if (!following && gap <= 0) { following = true; unseen = false }
        return following && gap > 0
    }

    fun toEnd() {
        following = true
        unseen = false
        finger = false
    }
}
