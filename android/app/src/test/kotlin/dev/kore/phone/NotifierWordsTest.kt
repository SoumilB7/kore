package dev.kore.phone

import dev.kore.phone.background.Notifier
import org.junit.Assert.assertEquals
import org.junit.Test

class NotifierWordsTest {
    @Test fun eachKindSaysWhatItAsks() {
        assertEquals("Asks to go ahead", Notifier.ask("permission"))
        assertEquals("Has a question", Notifier.ask("question"))
        assertEquals("Waiting for you", Notifier.ask("somethingNew"))
        assertEquals("Waiting for you", Notifier.ask(null))
        assertEquals("3 chats need you", Notifier.folded(3))
    }

    @Test fun notificationsAreAskedForOnceOnAndroid13AndLater() {
        assertEquals(true, Notifier.askFirst(33, granted = false, asked = false))
        assertEquals(false, Notifier.askFirst(33, granted = false, asked = true))
        assertEquals(false, Notifier.askFirst(35, granted = true, asked = false))
        assertEquals(false, Notifier.askFirst(32, granted = false, asked = false))
    }
}
