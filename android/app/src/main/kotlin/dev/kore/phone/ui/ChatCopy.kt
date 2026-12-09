package dev.kore.phone.ui

import android.app.Activity
import dev.kore.link.node.Control
import dev.kore.link.node.NodeClient
import dev.kore.link.trust.NodeKind
import dev.kore.phone.kore
import kotlinx.coroutines.launch

object ChatCopy {
    data class Clip(
        val device: String, val deviceName: String, val windowId: String, val chatId: String?, val sessionId: String?,
        val provider: String, val title: String,
    )

    data class Dev(val id: String, val name: String, val mac: Boolean, val via: List<String>)

    sealed class Route {
        data class Via(val mac: String) : Route()
        data class No(val line: String) : Route()
    }

    fun route(from: Dev, to: Dev): Route = when {
        from.mac && to.mac -> if (from.id == to.id) Route.Via(from.id) else Route.No("Copying between two Macs isn't offered")
        from.mac -> if (to.via.isEmpty() || from.id in to.via) Route.Via(from.id) else Route.No("${to.name} isn't one of ${from.name}'s boxes")
        to.mac -> if (from.via.isEmpty() || to.id in from.via) Route.Via(to.id) else Route.No("${from.name} isn't one of ${to.name}'s boxes")
        else -> (from.via.firstOrNull { it in to.via } ?: from.via.firstOrNull() ?: to.via.firstOrNull())?.let { Route.Via(it) }
            ?: Route.No("No Mac knows ${from.name} to copy from it")
    }

    fun command(id: String, clip: Clip, to: String, windowId: String, mac: String, again: Boolean = false) = Control.copyVia(
        id,
        Control.CopyEnd(clip.device.takeIf { it != mac }, clip.windowId, clip.chatId, clip.sessionId),
        Control.CopyEnd(to.takeIf { it != mac }, windowId),
        clip.provider, clip.title, again,
    )

    fun line(ok: Boolean, code: String?, message: String?, title: String, where: String, mac: String): String = when {
        ok -> "Copied “$title” to $where"
        code == "offline" || code == "expired" || (code == "busy" && message == null) -> "Not copied · $mac is out of reach"
        code == "timeout" -> "No word from $mac · look there before copying again"
        else -> refusalWords(code, message)
    }

    const val CAP = "copyVia"

    const val WAIT_MS = 15 * 60_000L

    const val AWAY_MS = 60_000L
}

private fun copyDev(n: NodeClient): ChatCopy.Dev {
    val d = n.device.value
    return ChatCopy.Dev(n.id.toString(), n.name, d.kind == NodeKind.MAC, d.via.map { it.toString() })
}

fun Activity.copyOffered(n: NodeClient?): Boolean {
    n ?: return false
    val mesh = kore.mesh
    val mac = if (n.device.value.kind == NodeKind.MAC) n else n.device.value.via.firstNotNullOfOrNull { id -> mesh.node(id) } ?: return false
    return ChatCopy.CAP in mesh.caps(mac)
}

fun Activity.copyChat(clip: ChatCopy.Clip) {
    kore.chatClip = clip
    Quiet.say(this, "Copied “${clip.title}” · paste it on a window")
}

fun Activity.pasteChat(to: NodeClient, windowId: String, windowName: String) {
    val clip = kore.chatClip ?: return
    val mesh = kore.mesh
    val from = mesh.node(clip.device) ?: return Quiet.say(this, "${clip.deviceName} isn't one of this phone's devices any more")
    val mac = when (val r = ChatCopy.route(copyDev(from), copyDev(to))) {
        is ChatCopy.Route.No -> return Quiet.say(this, r.line)
        is ChatCopy.Route.Via -> mesh.node(r.mac) ?: return Quiet.say(this, "That Mac isn't one of this phone's devices")
    }
    if (ChatCopy.CAP !in mesh.caps(mac)) return Quiet.say(this, "Update Kore on ${mac.name} to copy chats from here")
    val where = if (to.id == mac.id) windowName else to.name
    Quiet.say(this, "Copying “${clip.title}” to $where…", holdMs = ChatCopy.WAIT_MS)
    kore.scope.launch {
        val ask = java.util.UUID.randomUUID().toString()
        fun command(again: Boolean) = ChatCopy.command(ask, clip, to.id.toString(), windowId, mac.id.toString(), again)
        val r = mac.callAcross(command(false), command(true), ChatCopy.WAIT_MS, ChatCopy.AWAY_MS)
        val line = ChatCopy.line(r.bool("ok"), r.str("code"), r.str("message"), clip.title, where, mac.name)
        runOnUiThread {
            Quiet.say(this@pasteChat, line)
            kore.frontActivity?.takeIf { it !== this@pasteChat }?.let { Quiet.say(it, line) }
        }
    }
}
