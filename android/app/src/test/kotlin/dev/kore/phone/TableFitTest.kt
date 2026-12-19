package dev.kore.phone

import dev.kore.phone.ui.TableFit
import dev.kore.phone.ui.TableFit.Fit
import dev.kore.phone.ui.revertLine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TableFitTest {
    private val min = 72 * 3

    @Test fun aTableThatFitsKeepsItsNaturalWidths() {
        assertEquals(Fit(listOf(200, 300, 150), scrolls = false), TableFit.fit(listOf(200, 300, 150), listOf(0, 0, 0), 1000, min))
    }

    @Test fun aWideTableWrapsItsWidestColumnsMostAndUsesTheWholeWidth() {
        val fit = TableFit.fit(listOf(240, 1800, 900), listOf(0, 0, 0), 1000, min)
        assertEquals(false, fit.scrolls)
        assertEquals(1000, fit.widths.sum())
        assertTrue(fit.widths.all { it >= min })
        assertTrue(fit.widths[0] in min..240)
        assertTrue(fit.widths[1] > fit.widths[2])
        assertTrue(fit.widths.zip(listOf(240, 1800, 900)).all { (w, n) -> w <= n })
    }

    @Test fun tooManyColumnsForTheMinimumScrollSideways() {
        val five = TableFit.fit(List(5) { 400 }, List(5) { 0 }, 1032, min)
        assertEquals(Fit(List(5) { 400 }, scrolls = true), five)
        assertEquals(false, TableFit.fit(List(4) { 400 }, List(4) { 0 }, 1032, min).scrolls)
    }

    @Test fun narrowColumnsUnderTheMinimumStillFitAsAGrid() {
        assertEquals(Fit(listOf(100, 120), scrolls = false), TableFit.fit(listOf(100, 120), listOf(0, 0), 1000, min))
    }

    @Test fun nothingIsAnEmptyGrid() {
        assertEquals(Fit(emptyList(), scrolls = false), TableFit.fit(emptyList(), emptyList(), 1000, min))
    }

    @Test fun aColumnNeverGetsLessThanItsLongestWord() {
        val wide = TableFit.fit(listOf(400, 300, 300, 200, 500), listOf(150, 260, 260, 180, 240), 984, 189)
        assertEquals(true, wide.scrolls)
        assertTrue(wide.widths.zip(listOf(150, 260, 260, 180, 240)).all { (w, word) -> w >= word })
        val fit = TableFit.fit(listOf(400, 300, 500), listOf(150, 260, 240), 984, 189)
        assertTrue(fit.widths.zip(listOf(150, 260, 240)).all { (w, word) -> w >= maxOf(189, word) })
    }

    @Test fun atTheLargestFontAWideTableScrollsWithShortColumnsWholeAndLongOnesCapped() {
        val screen = 984; val col = 189; val largest = 2.0
        val natural = listOf(260, 1400, 200); val words = listOf(150, 230, 140)
        assertEquals(false, TableFit.fit(natural, words, screen, col).scrolls)
        val zoomed = TableFit.fit(natural.map { (it * largest).toInt() }, words.map { (it * largest).toInt() }, screen, col)
        assertEquals(Fit(listOf(520, screen * 2 / 3, 400), scrolls = true), zoomed)
        assertTrue(zoomed.widths.sum() > screen)
    }

    @Test fun aWordLongerThanTheCapKeepsItsWidthWhenScrolling() {
        val fit = TableFit.fit(listOf(900, 1500, 900), listOf(800, 700, 200), 984, 189)
        assertEquals(Fit(listOf(800, 700, 656), scrolls = true), fit)
    }

    @Test fun theRevertLineSaysWhatItDoes() {
        assertEquals("The chat goes back to before this message. Its text returns to the field.", revertLine(prompt = true))
        assertEquals("The chat goes back to this answer; what came after it leaves.", revertLine(prompt = false))
        assertTrue(!revertLine(true).contains("files") && !revertLine(false).contains("files"))
    }
}
