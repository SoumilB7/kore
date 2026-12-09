package dev.kore.phone

import dev.kore.phone.ui.Offers
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OffersTest {
    private fun caps(json: String) = Offers.caps(Json.parseToJsonElement(json).jsonObject)
    private val mac = caps("""{"t":"welcome","caps":["tx","attn","blob","commands","control","raise","history","diff","group","board"]}""")
    private val box = caps("""{"t":"welcome","caps":["tx","attn","commands","control","box","device","history","blob","diff"]}""")

    @Test fun aMacsWindowsOfferGroupsAndBoards() {
        assertEquals(listOf("Rename…", "Show on the Mac", "Group", "Attach to board", "Close tab"), Offers.tabItems(mac, box = false, hasBoards = true, closable = true))
        assertEquals(listOf("Rename…", "Show on the Mac", "Group"), Offers.tabItems(mac, box = false, hasBoards = false, closable = false))
        assertEquals(listOf("Board", "Reopen closed tab"), Offers.newItems(mac, canReopen = true))
    }

    @Test fun aBoxsWindowsOfferTabsOnly() {
        assertEquals(listOf("Rename…", "Close tab"), Offers.tabItems(box, box = true, hasBoards = true, closable = true))
        assertEquals(listOf("Reopen closed tab"), Offers.newItems(box, canReopen = true))
        assertFalse(Offers.groups(box))
        assertFalse(Offers.boards(box))
    }

    @Test fun aBoxLayingOutItsWindowsOffersGroupsBoardsAndOrder() {
        val current = box + "layout-authority"
        val active = Json.parseToJsonElement("""{"layout":{"mode":"active","generation":1}}""").jsonObject
        val legacy = Json.parseToJsonElement("""{"layout":{"mode":"legacy","generation":0}}""").jsonObject
        assertTrue(Offers.laid(current, active))
        assertFalse(Offers.laid(current, legacy) || Offers.laid(box, active) || Offers.laid(current, null))
        assertEquals(listOf("Rename…", "Move up", "Move down", "Group", "Attach to board", "Close tab"),
            Offers.tabItems(current, box = true, hasBoards = true, closable = true, laid = true, up = true, down = true))
        assertEquals(listOf("Rename…", "Move down", "Group"), Offers.tabItems(current, box = true, hasBoards = false, closable = false, laid = true, up = false, down = true))
        assertEquals(listOf("Board", "Reopen closed tab"), Offers.newItems(current, canReopen = true, laid = true))
        assertEquals(listOf("Rename…", "Close tab"), Offers.tabItems(current, box = true, hasBoards = true, closable = true, laid = false, up = true, down = true))
        assertEquals(listOf("Close board"), Offers.boardItems(current, laid = true))
        assertEquals(emptyList<String>(), Offers.boardItems(current, laid = false))
    }

    @Test fun aBoardClosesFromItsTitle() {
        assertEquals(listOf("Close board"), Offers.boardItems(mac))
        assertEquals(listOf("Close board"), Offers.boardItems(mac - "group" - "board"))
        assertEquals(emptyList<String>(), Offers.boardItems(box))
    }

    @Test fun theWelcomeNotTheKindDecides() {
        assertTrue("Group" in Offers.tabItems(box + "group", box = true, hasBoards = false, closable = false))
        assertFalse("Group" in Offers.tabItems(mac - "group", box = false, hasBoards = false, closable = false))
        assertEquals(emptySet<String>(), Offers.caps(null))
    }

    @Test fun anOlderMacKeepsItsGroupsAndBoards() {
        val older = mac - "group" - "board"
        assertEquals(listOf("Rename…", "Show on the Mac", "Group", "Attach to board"), Offers.tabItems(older, box = false, hasBoards = true, closable = false))
        assertEquals(listOf("Board"), Offers.newItems(older, canReopen = false))
        val olderBox = caps("""{"t":"welcome","caps":["tx","attn","commands","control","box","history"]}""")
        assertEquals(listOf("Rename…"), Offers.tabItems(olderBox, box = true, hasBoards = true, closable = false))
        assertEquals(emptyList<String>(), Offers.newItems(olderBox, canReopen = false))
        assertFalse(Offers.groups(emptySet()) || Offers.boards(emptySet()))
    }

    @Test fun attachSaysWhyWhenFilesCantGo() {
        assertNull(Offers.uploadsOff(box, control = true, box = true, name = "mybox"))
        assertNull(Offers.uploadsOff(mac, control = true, box = false, name = "MacBook"))
        val old = box - "blob"
        assertEquals("Files need a newer kore-host on mybox.", Offers.uploadsOff(old, control = true, box = true, name = "mybox"))
        assertEquals("This phone can only watch mybox.", Offers.uploadsOff(old - "history", control = false, box = true, name = "mybox"))
        assertEquals("Files need a newer Kore on MacBook.", Offers.uploadsOff(mac - "blob", control = true, box = false, name = "MacBook"))
    }

    @Test fun beforeTheFirstWelcomeTheLastCapsHold() {
        assertEquals(mac, Offers.caps(null, mac))
        assertEquals(listOf("Rename…", "Show on the Mac", "Group", "Attach to board"), Offers.tabItems(Offers.caps(null, mac), box = false, hasBoards = true, closable = false))
        assertEquals(listOf("Board"), Offers.newItems(Offers.caps(null, mac), canReopen = false))
        assertEquals(emptySet<String>(), Offers.caps(null, null))
        assertEquals(box, Offers.caps(Json.parseToJsonElement("""{"t":"welcome","caps":["tx","attn","commands","control","box","device","history","blob","diff"]}""").jsonObject, mac))
        assertEquals("Not connected to mybox.", Offers.uploadsOff(box, control = true, box = true, name = "mybox", welcomed = false))
        assertEquals("Not connected to MacBook.", Offers.uploadsOff(emptySet(), control = false, box = false, name = "MacBook", welcomed = false))
        assertNull(Offers.uploadsOff(mac, control = true, box = false, name = "MacBook", welcomed = true))
    }
}
