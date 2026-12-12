package dev.kore.phone.ui

object TableFit {
    sealed class Fit {
        data class Grid(val widths: List<Int>) : Fit()
        data object Stacked : Fit()
    }

    fun fit(natural: List<Int>, words: List<Int>, width: Int, min: Int): Fit {
        if (natural.isEmpty() || width <= 0) return Fit.Stacked
        val least = natural.indices.map { maxOf(min, words.getOrElse(it) { 0 }) }
        if (least.sum() > width) return Fit.Stacked
        if (natural.sum() <= width) return Fit.Grid(natural.map { maxOf(it, 1) })
        val wants = natural.indices.map { maxOf(0, natural[it] - least[it]) }
        val room = width - least.sum()
        val asked = wants.sum()
        val widths = natural.indices.map { least[it] + if (asked == 0) 0 else (wants[it].toLong() * room / asked).toInt() }.toMutableList()
        val left = width - widths.sum()
        val widest = natural.indices.maxBy { natural[it] }
        widths[widest] = minOf(maxOf(natural[widest], least[widest]), widths[widest] + left)
        return Fit.Grid(widths)
    }

    data class Headers(val width: Int, val above: List<Boolean>)

    fun headers(natural: List<Int>, words: List<Int>, min: Int, cap: Int): Headers {
        val width = (natural.maxOrNull() ?: 0).coerceIn(min, maxOf(min, cap))
        return Headers(width, words.map { it > width })
    }
}
