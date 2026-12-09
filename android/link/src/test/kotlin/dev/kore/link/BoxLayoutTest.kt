package dev.kore.link

import dev.kore.link.net.NetDialer
import dev.kore.link.node.BoxAway
import dev.kore.link.node.NodeClient
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Test

/** S6d: the phone says it lays out a box's windows through the box, keeps who lays them out, and holds back what can't wait (D7). */
class BoxLayoutTest {
    private fun o(json: String) = Json.parseToJsonElement(json).jsonObject

    @Test fun thePhoneSaysItLaysOutThroughTheBox() {
        assertEquals("layout-authority", NetDialer.LAYOUT_CAP)
    }

    /** `layout` rides snapshots and the deltas that change it; a delta without it keeps the last. */
    @Test fun whoLaysOutTheWindowsIsKeptFromDeltas() {
        val snap = o("""{"t":"snapshot","rev":1,"windows":[],"chats":[],"layout":{"mode":"legacy","generation":0}}""")
        val switched = NodeClient.merge(snap, o("""{"t":"delta","rev":2,"layout":{"mode":"active","generation":1}}"""))
        assertEquals("active", switched["layout"]!!.jsonObject["mode"].toString().trim('"'))
        val later = NodeClient.merge(switched, o("""{"t":"delta","rev":3,"chats":[]}"""))
        assertEquals("active", later["layout"]!!.jsonObject["mode"].toString().trim('"'))
    }

    @Test fun aBoxAwayQueuesMessagesRefusesLayoutAndClosingAndLeavesTheRest() {
        assertEquals(BoxAway.Way.QUEUE, BoxAway.way("chat.send", box = true))
        for (t in listOf("tab.move", "group.set", "group.close", "board.attach", "board.close", "window.close", "window.reopen", "chat.close", "chat.rollback", "chat.reminder")) {
            assertEquals(t, BoxAway.Way.REFUSE, BoxAway.way(t, box = true))
        }
        assertEquals(BoxAway.Way.WAIT, BoxAway.way("chat.stop", box = true))
        assertEquals(BoxAway.Way.WAIT, BoxAway.way("tab.move", box = false))
        assertEquals(BoxAway.Way.WAIT, BoxAway.way("chat.send", box = false))
        assertEquals("mybox is out of reach: that waits until it's back.", BoxAway.line("mybox"))
    }
}
