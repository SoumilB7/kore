package dev.kore.phone

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AwayTest {
    @Test fun leavingForCameraHidesTheChatAtOnceAndKeepsTheLinkForTheLongGrace() {
        var hidden = 0
        val away = Away { hidden++ }
        assertTrue(away.started())
        assertFalse(away.started())
        assertNull(away.stopped())
        assertEquals(0, hidden)
        away.picking = true
        assertEquals(Away.PICK_GRACE_MS, away.stopped())
        assertEquals(1, hidden)
        assertTrue(away.started())
        assertFalse(away.picking)
        assertEquals(Away.OFF_SCREEN_GRACE_MS, away.stopped())
        assertEquals(2, hidden)
    }
}
