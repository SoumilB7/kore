package dev.kore.phone.ui

object TableFit {
    data class Fit(val widths: List<Int>, val scrolls: Boolean)

    fun fit(natural: List<Int>, words: List<Int>, width: Int, min: Int): Fit {
        if (natural.sum() <= width) return Fit(natural.map { maxOf(it, 1) }, scrolls = false)
        val least = natural.indices.map { maxOf(min, words.getOrElse(it) { 0 }) }
        if (least.sum() > width) {
            val cap = maxOf(min, width * 2 / 3)
            return Fit(natural.indices.map { maxOf(words.getOrElse(it) { 0 }, minOf(natural[it], cap), 1) }, scrolls = true)
        }
        val wants = natural.indices.map { maxOf(0, natural[it] - least[it]) }
        val room = width - least.sum()
        val asked = wants.sum()
        val widths = natural.indices.map { least[it] + if (asked == 0) 0 else (wants[it].toLong() * room / asked).toInt() }.toMutableList()
        val left = width - widths.sum()
        val widest = natural.indices.maxBy { natural[it] }
        widths[widest] = minOf(maxOf(natural[widest], least[widest]), widths[widest] + left)
        return Fit(widths, scrolls = false)
    }
}
