package dev.kore.phone

import dev.kore.phone.ui.TextPick
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TextPickTest {
    @Test fun messagesAndAnswersPickToolRowsDont() {
        for (kind in listOf("user", "answer", "plan")) assertTrue(kind, TextPick.selectable(kind))
        for (kind in listOf("tool", "thinking", "agent", "summary", "notice", "divider", null)) assertFalse("$kind", TextPick.selectable(kind))
    }

    @Test fun aTapIsShortAndStill() {
        assertTrue(TextPick.isTap(3f, 4f, 120, slop = 8, longPressMs = 400))
        assertFalse(TextPick.isTap(6f, 7f, 120, slop = 8, longPressMs = 400))
        assertFalse(TextPick.isTap(0f, 0f, 400, slop = 8, longPressMs = 400))
    }

    @Test fun messageSitsAfterTheSystemsItems() {
        assertTrue(TextPick.ORDER in 9 until 100)
        assertEquals("Message…", TextPick.MESSAGE)
    }
}
