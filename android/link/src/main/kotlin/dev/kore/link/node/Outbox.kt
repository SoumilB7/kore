package dev.kore.link.node

class Outbox<T>(private val ttlMs: Long = TTL_MS, private val now: () -> Long) {
    private class Entry<T>(val id: String, val at: Long, val item: T, val ttl: Long)

    private val entries = ArrayList<Entry<T>>()

    @Synchronized
    fun add(id: String, item: T, ttl: Long = ttlMs): Boolean {
        if (entries.any { it.id == id }) return false
        entries += Entry(id, now(), item, ttl)
        return true
    }

    @Synchronized
    fun drain(): List<Pair<String, T>> {
        val t = now()
        val fresh = entries.filter { t - it.at < it.ttl }
        entries.removeAll(fresh.toSet())
        return fresh.map { it.id to it.item }
    }

    @Synchronized
    fun expire(): List<String> {
        val t = now()
        val old = entries.filter { t - it.at >= it.ttl }
        entries.removeAll(old.toSet())
        return old.map { it.id }
    }

    @Synchronized
    fun remove(id: String): Boolean = entries.removeAll { it.id == id }

    @Synchronized
    fun nextExpiry(): Long? = entries.minOfOrNull { it.at + it.ttl }

    @Synchronized
    fun ids(): Set<String> = entries.mapTo(LinkedHashSet()) { it.id }

    companion object {
        const val TTL_MS = 30_000L
    }
}
