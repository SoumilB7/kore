package dev.kore.phone.ui

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.text.TextPaint
import android.text.style.ClickableSpan
import android.view.View

/**
 * Where a link in a message really goes (LSX-5): a Markdown link's text can name one place and
 * point at another, so a tap shows the host first and opens only on Open. The host is shown in
 * ASCII (an international name as its `xn--` form), so a look-alike letter can't pass for
 * another site.
 */
object LinkHost {
    /** The host of a web link, the address of a mail link; null for anything Kore won't open. */
    fun shown(link: String): String? {
        val uri = runCatching { java.net.URI(link.trim()) }.getOrNull() ?: return null
        return when (uri.scheme?.lowercase()) {
            "http", "https" -> (uri.host ?: hostOf(uri.rawAuthority))?.takeIf { it.isNotEmpty() }?.let { ascii(it) }
            "mailto" -> uri.schemeSpecificPart?.substringBefore('?')?.takeIf { '@' in it }?.let { address ->
                address.substringBeforeLast('@') + "@" + ascii(address.substringAfterLast('@'))
            }
            else -> null
        }
    }

    /** `URI` leaves `host` null for a name with non-ASCII letters: it's the authority without its user and port. */
    private fun hostOf(authority: String?): String? {
        val rest = authority?.substringAfterLast('@') ?: return null
        if (rest.startsWith("[")) return null
        return rest.substringBefore(':').takeIf { it.isNotEmpty() && it.none { c -> c.isWhitespace() || c == '/' } }
    }

    private fun ascii(host: String): String = runCatching { java.net.IDN.toASCII(host, java.net.IDN.ALLOW_UNASSIGNED) }.getOrDefault(host).lowercase()
}

/** A link in a message: tinted as one, and a tap asks "Open <host>?" before anything opens. */
class HostLinkSpan(val link: String) : ClickableSpan() {
    override fun onClick(w: View) {
        (w.context as? Activity)?.openLink(link)
    }

    override fun updateDrawState(ds: TextPaint) {
        ds.color = K.accent
        ds.isUnderlineText = false
    }
}

/** The one line before a link opens: its host, and Open. */
fun Activity.openLink(link: String) {
    val host = LinkHost.shown(link) ?: return
    lateinit var s: Sheet
    s = Sheet(this).show {
        title("Open $host?")
        buttons("Open") {
            s.dismiss()
            runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link))) }
        }
    }
}
