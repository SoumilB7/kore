package dev.kore.phone

interface ChatContent

object ScreenPrivacy {
    const val SCREENSHOTS_DEFAULT = false

    fun secure(screenshotsAllowed: Boolean): Boolean = !screenshotsAllowed

    fun hiddenFromRecents(chatContent: Boolean): Boolean = chatContent
}
