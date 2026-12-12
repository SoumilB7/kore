package dev.kore.phone.ui

object QuestionLook {
    const val TYPE_ANSWER = "Type an answer"
    const val TYPE_HINT = "Your answer"

    const val PREVIEW_CUE = "Preview · hold to see it"

    const val DETAILS_ACTION = "Show details"

    const val PEEK = 96

    const val EDGE_FADE = 0

    const val LABEL_LINES = 1
    const val DESCRIPTION_LINES = Int.MAX_VALUE

    data class Row(val label: String, val description: String?, val preview: String?, val typed: Boolean = false)

    fun rows(options: List<Row>, other: Boolean): List<Row> {
        val picks = options.filter { it.label.isNotBlank() }
        return if (other || picks.isEmpty()) picks + Row(TYPE_ANSWER, null, null, typed = true) else picks
    }

    fun tapAnswers(questions: Int, multiple: Boolean, canSubmit: Boolean) = canSubmit && questions == 1 && !multiple

    fun overline(header: String?, tabs: Boolean): String =
        header?.trim()?.takeIf { it.isNotEmpty() && !tabs }?.let { "Needs you · $it" } ?: "Needs you"

    fun tabName(header: String?, index: Int): String = header?.trim()?.takeIf { it.isNotEmpty() } ?: "Question ${index + 1}"

    fun bodyCap(room: Int, composer: Int, chrome: Int, content: Int, peek: Int): Int {
        val left = maxOf(0, room - composer - chrome)
        return if (content <= left) left else left - minOf(peek, left / 4)
    }

    fun peek(keyboardUp: Boolean, peekPx: Int): Int = if (keyboardUp) 0 else peekPx

    data class Footer(val label: String, val goTo: Int?, val live: Boolean)

    fun footer(shown: Int, answered: List<Boolean>): Footer {
        val next = if (answered.getOrElse(shown) { false }) {
            (1 until answered.size).map { (shown + it) % answered.size }.firstOrNull { !answered[it] }
        } else null
        return if (next != null) Footer("Next", next, live = true) else Footer("Submit", null, live = answered.isNotEmpty() && answered.all { it })
    }
}
