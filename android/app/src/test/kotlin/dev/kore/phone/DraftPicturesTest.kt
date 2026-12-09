package dev.kore.phone

import dev.kore.link.node.Control
import dev.kore.phone.ui.DraftPictures
import dev.kore.phone.ui.DraftPictures.Mine
import dev.kore.phone.ui.DraftPictures.Pic
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * D5: a draft's pictures in step with the device's, each crossing the link once. Byte counts are
 * the `chat.setDraft` commands' JSON as the phone sends them.
 */
class DraftPicturesTest {
    private val d = DraftPictures()
    private fun pic(n: Int) = Pic(DraftPictures.sha256(byteArrayOf(n.toByte())), "photo$n.jpg", "image/jpeg", 2_400_000L + n)

    @Test fun nothingIsSaidBeforeTheDeviceIsHeard() {
        assertNull(d.toSay(listOf(Mine(pic(1), "blob-1"))))
        d.remote(emptyList(), emptyList())
        assertEquals(listOf(pic(1) to "blob-1"), d.toSay(listOf(Mine(pic(1), "blob-1"))))
    }

    @Test fun aPictureStillUploadingWaitsAndOneTheDeviceHoldsGoesByNameOnly() {
        d.remote(listOf(pic(1)), listOf(pic(1)))
        // The second hasn't its upload yet: nothing is said.
        assertNull(d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha), Mine(pic(2), null))))
        val say = d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha), Mine(pic(2), "blob-2")))!!
        assertEquals(listOf(pic(1) to null, pic(2) to "blob-2"), say)
        d.said(say.map { it.first })
        // The device's echo changes nothing, and nothing more is said.
        assertNull(d.remote(listOf(pic(1), pic(2)), listOf(pic(1), pic(2))))
        assertNull(d.toSay(listOf(Mine(pic(1), null), Mine(pic(2), "blob-2"))))
    }

    @Test fun theMacsPictureShowsHereAndItsRemovalThereRemovesItHere() {
        d.remote(emptyList(), emptyList())
        val added = d.remote(listOf(pic(7)), emptyList())!!
        assertEquals(listOf(pic(7)), added.add)
        assertEquals(emptySet<String>(), added.remove)
        // Shown here (its thumbnail), the device holds it: a message names it, nothing goes up.
        assertEquals(DraftPictures.REF + pic(7).sha, d.sendRef(pic(7), DraftPictures.REF + pic(7).sha))
        // Removed on the Mac: it goes here too; one picked here and not said yet stays.
        val gone = d.remote(emptyList(), listOf(pic(7), pic(8)))!!
        assertEquals(setOf(pic(7).sha), gone.remove)
        assertEquals(emptyList<Pic>(), gone.add)
    }

    @Test fun aRemovalHereIsSaidAsTheWholeListWithoutBytes() {
        d.remote(listOf(pic(1), pic(2)), listOf(pic(1), pic(2)))
        val say = d.toSay(listOf(Mine(pic(2), "blob-2")))!!
        assertEquals(listOf(pic(2) to null), say)
        val cmd = Control.setDraftFiles("c1", say.map { Control.DraftFile(it.first.sha, it.first.name, it.first.mime, it.first.size, it.second) })
        // One picture's name, no bytes: under 250 bytes for a 2.4 MB photo.
        val bytes = cmd.toString().toByteArray().size
        println("D5 phone: removal said in $bytes B")
        assert(bytes < 250) { "$bytes B" }
        assertNull(cmd["text"])
    }

    @Test fun aMessageNamesAPictureTheDeviceHoldsNotItsUploadAgain() {
        d.remote(emptyList(), emptyList())
        d.said(listOf(pic(3)))
        assertEquals(DraftPictures.REF + pic(3).sha, d.sendRef(pic(3), "blob-3"))
        // Not in the device's draft (refused): its upload.
        d.refused()
        assertEquals("blob-3", d.sendRef(pic(3), "blob-3"))
    }

    @Test fun atMostTenPicturesAreSaid() {
        d.remote(emptyList(), emptyList())
        val say = d.toSay((1..12).map { Mine(pic(it), "blob-$it") })!!
        assertEquals(DraftPictures.MOST, say.size)
    }
}
