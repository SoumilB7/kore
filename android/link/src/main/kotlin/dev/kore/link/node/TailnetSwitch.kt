package dev.kore.link.node

import dev.kore.link.net.Tailnet
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

class TailnetSwitch(private val tailnet: Tailnet, private val io: CoroutineDispatcher = Dispatchers.IO) {
    private val lock = Mutex()
    @Volatile private var wanted = false
    @Volatile var up = false
        private set

    fun want(on: Boolean) {
        wanted = on
    }

    suspend fun set(on: Boolean) {
        want(on)
        settle()
    }

    suspend fun settle() = lock.withLock { settleLocked() }

    private suspend fun settleLocked() {
        while (true) {
            val target = wanted
            if (up == target) break
            withContext(NonCancellable + io) {
                if (target) tailnet.start() else tailnet.stop()
                up = target
            }
        }
    }

    suspend fun logout() = lock.withLock {
        withContext(NonCancellable + io) {
            runCatching { tailnet.logout() }
            up = false
        }
        settleLocked()
    }
}
