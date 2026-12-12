package dev.kore.phone

import dev.kore.phone.ui.FollowEnd
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FollowEndTest {
    private val near = 48

    @Test fun atTheEndGrowthKeepsTheEnd() {
        val f = FollowEnd(near)
        assertTrue(f.laidOut(120))
        f.cameBelow()
        assertFalse(f.jump)
        assertFalse(f.laidOut(0))
        assertTrue(f.following)
    }

    @Test fun nearTheEndCountsAsTheEnd() {
        val f = FollowEnd(near)
        f.touched(); f.scrolled(30)
        assertTrue(f.following)
        assertTrue(f.released(30))
        assertTrue(f.laidOut(200))
    }

    @Test fun scrolledUpStaysAndShowsTheButton() {
        val f = FollowEnd(near)
        f.touched(); f.scrolled(400)
        assertFalse(f.released(900))
        assertFalse(f.following)
        assertFalse(f.jump)
        f.cameBelow()
        assertFalse(f.laidOut(1300))
        assertTrue(f.jump)
    }

    @Test fun theReadersFingerWins() {
        val f = FollowEnd(near)
        f.touched()
        assertFalse(f.laidOut(200))
        f.scrolled(10)
        assertFalse(f.laidOut(200))
        assertTrue(f.released(10))
    }

    @Test fun programmaticScrollsDontStopFollowing() {
        val f = FollowEnd(near)
        f.scrolled(5000)
        assertTrue(f.following)
        assertTrue(f.laidOut(5000))
    }

    @Test fun sendOrTheButtonGoesToTheEndAndFollows() {
        val f = FollowEnd(near)
        f.touched(); f.released(2000); f.cameBelow()
        assertTrue(f.jump)
        f.toEnd()
        assertTrue(f.following)
        assertFalse(f.jump)
        assertTrue(f.laidOut(80))
    }

    @Test fun reachingTheEndByScrollResumes() {
        val f = FollowEnd(near)
        f.touched(); f.released(700); f.cameBelow()
        f.touched(); f.scrolled(0)
        assertTrue(f.following)
        assertFalse(f.jump)
        assertEquals(false, f.released(0))
    }

    @Test fun contentFoldingUpToTheEndResumes() {
        val f = FollowEnd(near)
        f.touched(); f.released(300)
        assertFalse(f.following)
        assertFalse(f.laidOut(0))
        assertTrue(f.following)
        assertTrue(f.laidOut(60))
    }

    @Test fun resizeAtTheEndKeepsIt() {
        val f = FollowEnd(near)
        assertTrue(f.laidOut(260, resized = true))
        f.touched(); f.released(900)
        assertFalse(f.laidOut(1160, resized = true))
        assertFalse(f.jump)
    }

    @Test fun aRowGrowingBelowWhileReadingAboveShowsTheButton() {
        val f = FollowEnd(near)
        f.touched(); f.scrolled(250); assertFalse(f.released(250))
        assertFalse(f.jump)
        assertFalse(f.laidOut(390))
        assertTrue(f.jump)
    }

    @Test fun theReadersOwnScrollIsntNew() {
        val f = FollowEnd(near)
        f.touched(); f.released(300)
        f.touched(); f.scrolled(700); f.released(700)
        assertFalse(f.laidOut(700))
        assertFalse(f.jump)
    }

    @Test fun aSelectionHoldsTheListUntilItsToolbarCloses() {
        val f = FollowEnd(near)
        f.picked(true)
        assertTrue(f.holding)
        assertFalse(f.laidOut(300))
        assertFalse(f.laidOut(600))
        f.scrolled(600)
        assertTrue(f.following)
        assertFalse(f.jump)
        f.picked(false)
        assertFalse(f.holding)
        assertTrue(f.laidOut(600))
    }

    @Test fun aScrollEndingDuringASelectionStaysPut() {
        val f = FollowEnd(near)
        f.picked(true)
        f.touched(); f.scrolled(20)
        assertFalse(f.released(20))
        assertTrue(f.holding)
        assertFalse(f.laidOut(200))
        f.picked(false)
        assertTrue(f.laidOut(200))
    }

    @Test fun theReadersOwnFoldIsntNew() {
        val f = FollowEnd(near)
        f.touched(); f.scrolled(800); f.released(800)
        assertFalse(f.following)
        f.ownChange()
        assertFalse(f.laidOut(1400))
        assertFalse(f.jump)
        f.ownChange()
        assertFalse(f.laidOut(800))
        assertFalse(f.jump)
        assertFalse(f.laidOut(900))
        f.cameBelow()
        assertTrue(f.jump)
    }
}
