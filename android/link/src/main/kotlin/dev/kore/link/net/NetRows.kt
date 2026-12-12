package dev.kore.link.net

data class NetRow(
    val name: String,
    val index: Int,
    val mtu: Int,
    val up: Boolean,
    val loopback: Boolean,
    val pointToPoint: Boolean,
    val multicast: Boolean,
    val addrs: List<String>,
    val default: Boolean,
    val gateway: String,
)

// tsnet never reaches control with an empty interface list; some phones briefly list no networks.
object NetRows {
    fun pick(all: List<NetRow>, active: () -> NetRow?, java: () -> List<NetRow>): List<NetRow> {
        if (all.isNotEmpty()) return all
        active()?.let { return listOf(it.copy(default = true)) }
        val rows = java().filter { it.up && !it.loopback && it.addrs.isNotEmpty() }
        val first = rows.indexOfFirst { r -> r.addrs.any { '.' in it } }.takeIf { it >= 0 } ?: 0
        return rows.mapIndexed { i, r -> if (i == first) r.copy(default = true) else r }
    }
}
