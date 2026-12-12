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
        assertEquals(Fit.Grid(listOf(200, 300, 150)), TableFit.fit(listOf(200, 300, 150), listOf(0, 0, 0), 1000, min))
    }

    @Test fun aWideTableWrapsItsWidestColumnsMostAndUsesTheWholeWidth() {
        val fit = TableFit.fit(listOf(240, 1800, 900), listOf(0, 0, 0), 1000, min) as Fit.Grid
        assertEquals(1000, fit.widths.sum())
        assertTrue(fit.widths.all { it >= min })
        assertTrue(fit.widths[0] in min..240)
        assertTrue(fit.widths[1] > fit.widths[2])
        assertTrue(fit.widths.zip(listOf(240, 1800, 900)).all { (w, n) -> w <= n })
    }

    @Test fun tooManyColumnsForTheMinimumStack() {
        assertEquals(Fit.Stacked, TableFit.fit(List(5) { 400 }, List(5) { 0 }, 1032, min))
        assertTrue(TableFit.fit(List(4) { 400 }, List(4) { 0 }, 1032, min) is Fit.Grid)
    }

    @Test fun narrowColumnsUnderTheMinimumStillFitAsAGrid() {
        assertEquals(Fit.Grid(listOf(100, 120)), TableFit.fit(listOf(100, 120), listOf(0, 0), 1000, min))
    }

    @Test fun nothingOrNoRoomIsStacked() {
        assertEquals(Fit.Stacked, TableFit.fit(emptyList(), emptyList(), 1000, min))
        assertEquals(Fit.Stacked, TableFit.fit(listOf(100), listOf(0), 0, min))
    }

    @Test fun aColumnNeverGetsLessThanItsLongestWord() {
        assertEquals(Fit.Stacked, TableFit.fit(listOf(400, 300, 300, 200, 500), listOf(150, 260, 260, 180, 240), 984, 189))
        val fit = TableFit.fit(listOf(400, 300, 500), listOf(150, 260, 240), 984, 189) as Fit.Grid
        assertTrue(fit.widths.zip(listOf(150, 260, 240)).all { (w, word) -> w >= maxOf(189, word) })
    }

    @Test fun stackedHeadersFitTheirWidestUpToTheCap() {
        val min = 156; val cap = 360
        val short = TableFit.headers(listOf(120, 210, 90), listOf(60, 90, 90), min, cap)
        assertEquals(210, short.width)
        assertEquals(listOf(false, false, false), short.above)
        assertEquals(min, TableFit.headers(listOf(40), listOf(40), min, cap).width)
        val long = TableFit.headers(listOf(500, 100), listOf(200, 400), min, cap)
        assertEquals(cap, long.width)
        assertEquals(listOf(false, true), long.above)
    }

    @Test fun theRevertLineSaysWhatItDoes() {
        assertEquals("The chat goes back to before this message. Its text returns to the field.", revertLine(prompt = true))
        assertEquals("The chat goes back to this answer; what came after it leaves.", revertLine(prompt = false))
        assertTrue(!revertLine(true).contains("files") && !revertLine(false).contains("files"))
    }
}
