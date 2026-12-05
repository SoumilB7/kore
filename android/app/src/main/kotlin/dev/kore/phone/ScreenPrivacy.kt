package dev.kore.phone

/**
 * A screen that shows a chat's content (its messages, a diff, an image from it): kept out of
 * screenshots and screen recording unless the owner allows them, and out of the recent apps'
 * thumbnails always (LSX-4).
 */
interface ChatContent

/** What a screen allows: one rule for every screen, read at its creation. */
object ScreenPrivacy {
    /** "Allow screenshots" before the owner sets it: off, so chat content is secure by default. */
    const val SCREENSHOTS_DEFAULT = false

    /** `FLAG_SECURE`: no screenshot, no recording, a blank thumbnail. */
    fun secure(screenshotsAllowed: Boolean): Boolean = !screenshotsAllowed

    /** The recent apps' thumbnail left blank (Android 13+), whatever screenshots allow. */
    fun hiddenFromRecents(chatContent: Boolean): Boolean = chatContent
}
