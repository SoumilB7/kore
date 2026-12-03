package dev.kore.phone

import dev.kore.phone.ui.LinkHost
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** LSX-5: a link's tap shows where it really goes, whatever its text says. */
class LinkHostTest {
    @Test fun aWebLinkShowsItsHostNotItsText() {
        assertEquals("evil.example", LinkHost.shown("https://evil.example/login?next=https://docs.kore.dev"))
        assertEquals("docs.kore.dev", LinkHost.shown("HTTPS://Docs.Kore.Dev/x"))
        assertEquals("box.local", LinkHost.shown("http://box.local:8080/"))
        // A user part that reads like the site: the host is what follows the @.
        assertEquals("evil.example", LinkHost.shown("https://docs.kore.dev@evil.example/"))
    }

    /** A look-alike name (Cyrillic "а" in "pаypal") shows as its xn-- form, never as the real one. */
    @Test fun anInternationalHostShowsInAscii() {
        val shown = LinkHost.shown("https://pаypal.com/")
        assertEquals("xn--pypal-4ve.com", shown)
        assertEquals("xn--pypal-4ve.com", LinkHost.shown("https://me@pаypal.com:443/x"))
    }

    @Test fun aMailLinkShowsItsAddress() {
        assertEquals("owner@kore.dev", LinkHost.shown("mailto:owner@kore.dev?subject=hi"))
    }

    /** Anything Kore won't open stays text: no host, no tap. */
    @Test fun otherSchemesAndJunkOpenNothing() {
        for (link in listOf("file:///etc/passwd", "javascript:alert(1)", "intent://x#Intent;end", "/Users/me/a.md", "https://", "not a link")) {
            assertNull(link, LinkHost.shown(link))
        }
    }
}
