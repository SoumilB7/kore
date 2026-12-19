package dev.kore.phone

import dev.kore.link.update.MacCopy
import dev.kore.link.update.ReleaseError
import dev.kore.link.update.UpdateOffer
import dev.kore.phone.ui.Updates
import dev.kore.phone.ui.Updates.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class UpdatesTest {
    private val github = UpdateOffer("0.3.15", "https://github.com/x/kore.apk", 20_000_000, "ab")
    private val mac = github.copy(url = MacCopy.MAC + "6f1c0000-0000-4000-8000-000000000001")

    @Test fun theFirstUpdateGoesOnByItselfOnceInstallsAreAllowed() {
        Updates.askedToAllow(github)
        assertEquals(Status.Available(github), Updates.status.value)
        assertNull(Updates.allowed(canInstall = false))
        assertEquals(github, Updates.allowed(canInstall = true))
        assertNull(Updates.allowed(canInstall = true))
    }

    @Test fun aFailedDownloadKeepsItsOfferAndAMacThatWentAwayIsNotOfferedATap() {
        val stopped = Updates.failed(mac, java.io.IOException("link"), macHere = true)
        assertEquals(Status.Problem("The download stopped.", mac), stopped)
        assertEquals(mac, Updates.offerOf(stopped))
        val gone = Updates.failed(mac, java.io.IOException("that Mac isn't here"), macHere = false) as Status.Problem
        assertNull(gone.offer)
        assertFalse(gone.line.contains("Tap"))
        assertEquals(Status.Problem("bad sum"), Updates.failed(github, ReleaseError("bad sum"), macHere = true))
        assertEquals(Status.Problem("The download stopped.", github), Updates.failed(github, java.io.IOException("reset"), macHere = true))
    }
}
