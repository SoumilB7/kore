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

/**
 * A service's Allow card on the phone (the owner, 2026-12-06: a pass is made only by the owner's
 * Allow, "on Mac or phone"): a box or a Mac asks (`service.ask`), the card says what the service
 * may do, where. Deny is the default (closing the card denies); Allow takes the fingerprint
 * (`kore_raise` signs the approval) and answers the device that asked. One card at a time, in
 * the order they came; one answered elsewhere, or over there, closes.
 */
class ServiceCards(
    private val scope: CoroutineScope,
    private val front: () -> Activity?,
    /** This phone's device id: what an Allow names as `by`. */
    private val me: () -> UUID,
) {
    private val main = Handler(Looper.getMainLooper())
    /** Waiting cards by "node/ask id", oldest first. */
    private val waiting = LinkedHashMap<String, Pair<NodeClient, ServiceWire.Ask>>()
    private var showing: Showing? = null

    private class Showing(val key: String, val sheet: Sheet) {
        /** Closed by an answer here or elsewhere: closing it says nothing more. */
        var settled = false
    }

    /** A node's waiting asks now ([NodeClient.serviceAsks]). */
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

    /** The next card, when a screen is in front and none shows. */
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
            // Deny is the default: closed without an answer, the device hears no.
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
                            else -> sheet.say("No fingerprint: nothing was allowed yet.")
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
