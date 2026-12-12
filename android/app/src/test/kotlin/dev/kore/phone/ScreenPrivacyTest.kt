package dev.kore.phone

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ScreenPrivacyTest {
    @Test fun screensAreSecureUntilScreenshotsAreAllowed() {
        assertTrue(ScreenPrivacy.secure(ScreenPrivacy.SCREENSHOTS_DEFAULT))
        assertFalse(ScreenPrivacy.secure(true))
    }

    @Test fun chatScreensNeverShowInRecents() {
        assertTrue(ScreenPrivacy.hiddenFromRecents(true))
        assertFalse(ScreenPrivacy.hiddenFromRecents(false))
    }

    @Test fun chatDiffAndImageScreensAreChatContent() {
        for (screen in listOf(dev.kore.phone.ui.ChatActivity::class, dev.kore.phone.ui.DiffActivity::class, dev.kore.phone.ui.ImageActivity::class)) {
            assertTrue(screen.simpleName, ChatContent::class.java.isAssignableFrom(screen.java))
        }
    }
}
