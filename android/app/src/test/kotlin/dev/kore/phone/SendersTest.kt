package dev.kore.phone

import dev.kore.phone.ui.Senders
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** A message's sender as the Mac's link sends it: tags, whispers, and the device they're on. */
class SendersTest {
    private fun o(s: String): JsonObject = Json.parseToJsonElement(s).jsonObject

    @Test fun aSenderElsewhereShowsItsDevice() {
        val mac = o("""{"kind":"chat","name":"Kore-main","short":"10ea5a9b","at":0}""")
        val box = o("""{"kind":"report","name":"Deploy","short":"c4f04bcf","at":0,"outcome":"ended its turn","device":"mybox","deviceName":"mybox"}""")
        assertEquals("Kore-main", Senders.label(mac, null))
        assertEquals("Kore-main · Mac", Senders.label(mac, "mybox"))
        assertEquals("Deploy", Senders.label(box, "mybox"))
        assertEquals("Deploy · mybox", Senders.label(box, null))
    }

    @Test fun aWakeIsItsReportsAndOutcomesCarryTheirTone() {
        val wake = o("""{"kind":"report","name":"Kore","short":"kore","at":0,"reports":[
            {"kind":"report","name":"Release","short":"aaaaaaaa","at":0,"outcome":"waiting on a card"},
            {"kind":"report","name":"Docs","short":"bbbbbbbb","at":0,"outcome":"its CLI ended"}]}""")
        assertEquals(listOf("Release", "Docs"), Senders.chips(wake).map { it["name"].toString().trim('"') })
        assertEquals("warn", Senders.tone("waiting on a card"))
        assertEquals("err", Senders.tone("its CLI ended"))
        assertNull(Senders.tone("ended its turn"))
        assertNull(Senders.tone("stopped"))
        // A chat's ask is no whisper.
        assertEquals(0, Senders.chips(o("""{"kind":"chat","name":"Kore-main","short":"10ea5a9b","at":0}""")).size)
    }
}
