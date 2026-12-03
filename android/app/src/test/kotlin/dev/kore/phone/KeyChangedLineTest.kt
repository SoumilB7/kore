package dev.kore.phone

import dev.kore.phone.ui.keyChangedLine
import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** R1-N1 / N5-3: a Mac's key change is said on its row in one plain line, for a day. */
class KeyChangedLineTest {
    private val at = 1_800_000_000_000L // 08:00 UTC

    @Test fun theLineIsPlainInLocalTime() {
        assertEquals("MacBook's key changed at 08:00. If this wasn't you, remove it.", keyChangedLine("MacBook", at, at + 60_000, ZoneId.of("UTC")))
        assertEquals("MacBook's key changed at 13:30. If this wasn't you, remove it.", keyChangedLine("MacBook", at, at + 60_000, ZoneId.of("Asia/Kolkata")))
    }

    @Test fun aDayLaterOrNeverItIsGone() {
        assertNull(keyChangedLine("MacBook", null))
        assertNull(keyChangedLine("MacBook", at, at + 24 * 3600_000L + 1, ZoneId.of("UTC")))
    }
}
