package dev.kore.phone.ui

object TableCopy {
    fun text(header: List<String>, rows: List<List<String>>): String =
        (listOf(header) + rows).joinToString("\n") { it.joinToString("\t") }
}
