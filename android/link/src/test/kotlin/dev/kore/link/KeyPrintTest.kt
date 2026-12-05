package dev.kore.link

import dev.kore.link.trust.KeyPrint
import org.junit.Test
import org.junit.Assert.assertEquals

/** The phone's key print is the Mac card's (KoreTrust `KeyPrint`): SHA-256("abc") starts ba7816bf8f01. */
class KeyPrintTest {
    @Test fun theSameDigitsAsTheMacShows() {
        assertEquals("ba78 16bf 8f01", KeyPrint.groups("abc".toByteArray()))
    }
}
