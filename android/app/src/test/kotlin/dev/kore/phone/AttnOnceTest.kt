package dev.kore.phone

import dev.kore.phone.background.AttnOnce
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** A phone linked to a box and to the Mac that passes the box's alerts on hears each once. */
class AttnOnceTest {
    private val box = "0b0b0b0b-0000-0000-0000-00000000000b"
    private val mac = "0a0a0a0a-0000-0000-0000-00000000000a"
    private fun json(s: String) = Json.parseToJsonElement(s).jsonObject
    private val boxTurn = json("""{"chatId":"c1","turnId":"t1","outcome":"finished"}""")
    private val macTurn = json("""{"chatId":"MAC-CHAT","turnId":"t1","outcome":"finished","via":{"node":"${box.uppercase()}","chatId":"c1"}}""")
    private val boxCard = json("""{"key":"c1/k1","chatId":"c1","cardId":"k1","kind":"permission"}""")
    private val macCard = json("""{"key":"MAC-CHAT/k1","chatId":"MAC-CHAT","cardId":"k1","kind":"permission","via":{"node":"$box","chatId":"c1"}}""")

    @Test fun aBoxTurnEndIsHeardOnceWhicheverDeviceTellsItFirst() {
        val once = AttnOnce()
        assertTrue(once.turn(mac, macTurn))
        assertFalse(once.turn(box, boxTurn))
        val other = AttnOnce()
        assertTrue(other.turn(box, boxTurn))
        assertFalse(other.turn(mac, macTurn))
        // The box resending it on a reconnect is still not news.
        assertFalse(other.turn(box, boxTurn))
    }

    @Test fun aMacsOwnChatsAndOtherTurnsStayApart() {
        val once = AttnOnce()
        assertTrue(once.turn(box, boxTurn))
        assertTrue(once.turn(mac, json("""{"chatId":"c1","turnId":"t1"}""")))
        assertTrue(once.turn(box, json("""{"chatId":"c1","turnId":"t2"}""")))
    }

    @Test fun aBoxCardIsRaisedByOneDeviceAndFreedWhenItGoes() {
        val once = AttnOnce()
        val fromBox = once.card(box, boxCard)!!
        val fromMac = once.card(mac, macCard)!!
        assertEquals(fromBox, fromMac)
        assertTrue(once.claim(fromBox, box))
        assertFalse(once.claim(fromMac, mac))
        // The holder telling it again still holds it.
        assertTrue(once.claim(fromBox, box))
        // Only the holder frees it.
        once.release(fromMac, mac)
        assertFalse(once.claim(fromMac, mac))
        once.release(fromBox, box)
        assertTrue(once.claim(fromMac, mac))
        // The holder's link ending frees what it held.
        once.releaseAll(mac)
        assertTrue(once.claim(fromBox, box))
    }

    @Test fun keepsABoundedMemoryOfTurns() {
        val once = AttnOnce(turnsKept = 2)
        listOf("t1", "t2", "t3").forEach { assertTrue(once.turn(box, json("""{"chatId":"c1","turnId":"$it"}"""))) }
        assertTrue(once.turn(box, json("""{"chatId":"c1","turnId":"t1"}""")))
        assertFalse(once.turn(box, json("""{"chatId":"c1","turnId":"t3"}""")))
    }

    /** 0.3.14 (F30): a turn end seen on any viewer takes its alert down, whichever device raised it, once. */
    @Test fun aTurnEndSeenAnywhereTakesDownItsAlert() {
        val once = AttnOnce()
        once.alerted(mac, json("""{"chatId":"MAC-CHAT","turnId":"t1","at":100,"via":{"node":"${box.uppercase()}","chatId":"c1"}}"""))
        assertNull(once.seen(box, "c1", 50.0))
        assertEquals(AttnOnce.Alert(mac, "MAC-CHAT", 100.0), once.seen(box, "c1", 100.0))
        assertNull(once.seen(box, "c1", 100.0))
        // A card that came since holds the chat's notification: seen, it stays.
        once.alerted(box, json("""{"chatId":"c1","turnId":"t2","at":200}"""))
        once.needs(box, "c1")
        assertNull(once.seen(box, "c1", 300.0))
        // Another device's chat of the same id is another chat.
        once.alerted(mac, json("""{"chatId":"c1","turnId":"t3","at":300}"""))
        assertNull(once.seen(box, "c1", 300.0))
    }
}
