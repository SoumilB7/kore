package dev.kore.phone.ui

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.widget.LinearLayout
import dev.kore.link.node.NodeClient
import dev.kore.link.trust.ServiceWire
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

class ServiceCards(
    private val scope: CoroutineScope,
    private val front: () -> Activity?,
    private val me: () -> UUID,
) {
    private val main = Handler(Looper.getMainLooper())
    private val waiting = LinkedHashMap<String, Pair<NodeClient, ServiceWire.Ask>>()
    private var showing: Showing? = null

    private class Showing(val key: String, val sheet: Sheet) {
        var settled = false
    }

    fun changed(node: NodeClient, asks: List<ServiceWire.Ask>) = main.post {
        val prefix = "${node.id}/"
        val keys = asks.map { prefix + it.id }.toSet()
        waiting.keys.filter { it.startsWith(prefix) && it !in keys }.forEach { waiting.remove(it) }
        asks.forEach { waiting.putIfAbsent(prefix + it.id, node to it) }
        showing?.let { s ->
            if (s.key !in waiting) {
                s.settled = true
                s.sheet.dismiss()
            }
        }
        showNext()
    }

    fun showNext() {
        if (Looper.myLooper() != Looper.getMainLooper()) return run { main.post { showNext() } }
        if (showing?.sheet?.isShowing == true) return
        showing = null
        val a = front() ?: return
        val (key, entry) = waiting.entries.firstOrNull()?.let { it.key to it.value } ?: return
        val (node, ask) = entry
        val card = ServiceWire.card(ask)
        lateinit var s: Showing
        val sheet = Sheet(a)
        s = Showing(key, sheet)
        showing = s
        sheet.onDismiss {
            if (!s.settled) {
                s.settled = true
                node.denyService(ask)
            }
            if (showing === s) showing = null
            main.post { showNext() }
        }
        sheet.show {
            title(card.title, card.note)
            custom(facts(a, card.facts))
            buttons("Allow", cancel = "Deny") {
                sheet.say("")
                scope.launch {
                    val why = node.allowService(ask, me())
                    main.post {
                        when (why) {
                            null -> {
                                s.settled = true
                                sheet.dismiss()
                                Quiet.say(a, "Allowed ${ask.approval.name} on ${ask.machineName.ifBlank { node.name }}")
                            }
                            "gone" -> {
                                s.settled = true
                                sheet.dismiss()
                            }
                            "offline" -> sheet.say("${node.name} isn't connected now: nothing was allowed.")
                            "unanswered" -> sheet.say("${node.name} didn't answer: nothing may have been allowed.")
                            "cancelled" -> sheet.say("No fingerprint: nothing was allowed yet.")
                            else -> {
                                s.settled = true
                                sheet.dismiss()
                                Quiet.say(a, why.removePrefix(dev.kore.link.node.NodeClient.REFUSED).ifBlank { "Not allowed on ${ask.machineName.ifBlank { node.name }}." })
                            }
                        }
                    }
                }
            }
        }
    }

    private fun facts(a: Activity, facts: List<Triple<String, String, Boolean>>) = a.column().apply {
        setPadding(a.dp(4), a.dp(6), a.dp(4), a.dp(2))
        for ((name, value, mono) in facts) addView(LinearLayout(a).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, a.dp(3), 0, a.dp(3))
            addView(a.label(name).apply { type(Type.Caption); setTextColor(Tone.faint) }, LinearLayout.LayoutParams(a.dp(84), ViewGroup.LayoutParams.WRAP_CONTENT))
            addView(a.label(value).apply { type(Type.Callout); setTextColor(Tone.text); if (mono) typeface = android.graphics.Typeface.MONOSPACE }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        })
    }
}
