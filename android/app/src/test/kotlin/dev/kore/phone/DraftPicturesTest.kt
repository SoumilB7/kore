package dev.kore.phone

import dev.kore.link.node.Control
import dev.kore.phone.ui.DraftPictures
import dev.kore.phone.ui.DraftPictures.Mine
import dev.kore.phone.ui.DraftPictures.Pic
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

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
        assertNull(d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha), Mine(pic(2), null))))
        val say = d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha), Mine(pic(2), "blob-2")))!!
        assertEquals(listOf(pic(1) to null, pic(2) to "blob-2"), say)
        d.said(say.map { it.first })
        assertNull(d.remote(listOf(pic(1), pic(2)), listOf(pic(1), pic(2))))
        assertNull(d.toSay(listOf(Mine(pic(1), null), Mine(pic(2), "blob-2"))))
    }

    @Test fun theMacsPictureShowsHereAndItsRemovalThereRemovesItHere() {
        d.remote(emptyList(), emptyList())
        val added = d.remote(listOf(pic(7)), emptyList())!!
        assertEquals(listOf(pic(7)), added.add)
        assertEquals(emptySet<String>(), added.remove)
        assertEquals(DraftPictures.REF + pic(7).sha, d.sendRef(pic(7), DraftPictures.REF + pic(7).sha))
        val gone = d.remote(emptyList(), listOf(pic(7), pic(8)))!!
        assertEquals(setOf(pic(7).sha), gone.remove)
        assertEquals(emptyList<Pic>(), gone.add)
    }

    @Test fun twoPicturesFromTheDeviceAreNotSaidBackShortWhileTheSecondStillLoads() {
        d.remote(emptyList(), emptyList())
        val change = d.remote(listOf(pic(1), pic(2)), emptyList())!!
        assertEquals(listOf(pic(1), pic(2)), change.add)
        assertNull(d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha))))
        d.landed(pic(1).sha)
        assertNull(d.toSay(listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha))))
        assertNull(d.remote(listOf(pic(1), pic(2)), listOf(pic(1))))
        assertEquals(true, d.wanted(pic(2).sha))
        d.landed(pic(2).sha)
        val both = listOf(Mine(pic(1), DraftPictures.REF + pic(1).sha), Mine(pic(2), DraftPictures.REF + pic(2).sha))
        assertNull(d.toSay(both))
        assertEquals(listOf(pic(2) to null), d.toSay(both.drop(1)))
    }

    @Test fun aRemovalHereIsSaidAsTheWholeListWithoutBytes() {
        d.remote(listOf(pic(1), pic(2)), listOf(pic(1), pic(2)))
        val say = d.toSay(listOf(Mine(pic(2), "blob-2")))!!
        assertEquals(listOf(pic(2) to null), say)
        val cmd = Control.setDraftFiles("c1", say.map { Control.DraftFile(it.first.sha, it.first.name, it.first.mime, it.first.size, it.second) })
        val bytes = cmd.toString().toByteArray().size
        println("D5 phone: removal said in $bytes B")
        assert(bytes < 250) { "$bytes B" }
        assertNull(cmd["text"])
    }

    @Test fun aMessageNamesAPictureTheDeviceHoldsNotItsUploadAgain() {
        d.remote(emptyList(), emptyList())
        d.said(listOf(pic(3)))
        assertEquals(DraftPictures.REF + pic(3).sha, d.sendRef(pic(3), "blob-3"))
        d.refused()
        assertEquals("blob-3", d.sendRef(pic(3), "blob-3"))
    }

    @Test fun atMostTenPicturesAreSaid() {
        d.remote(emptyList(), emptyList())
        val say = d.toSay((1..12).map { Mine(pic(it), "blob-$it") })!!
        assertEquals(DraftPictures.MOST, say.size)
    }
}
