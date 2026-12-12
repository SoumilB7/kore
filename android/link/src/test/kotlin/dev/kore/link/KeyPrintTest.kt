package dev.kore.link

import dev.kore.link.trust.KeyPrint
import org.junit.Test
import org.junit.Assert.assertEquals

class KeyPrintTest {
    @Test fun theSameDigitsAsTheMacShows() {
        assertEquals("ba78 16bf 8f01", KeyPrint.groups("abc".toByteArray()))
    }
}
