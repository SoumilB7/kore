package dev.kore.phone

import dev.kore.link.net.Tailnet
import dev.kore.link.node.NodeDialer
import dev.kore.link.trust.Device

interface StandIn {
    val tailnet: Tailnet
    val dialer: NodeDialer
    val devices: List<Device>
}

object StandIns {
    @Volatile var current: StandIn? = null
}
