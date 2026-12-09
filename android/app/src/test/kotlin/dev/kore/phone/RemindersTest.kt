package dev.kore.phone

import dev.kore.phone.ui.Reminders
import java.time.ZoneId
import java.time.ZonedDateTime
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A box chat's reminder on the phone (S6, D9, D10): the Mac's picks, at a fixed instant; a dot once it came. */
class RemindersTest {
    private val zone = ZoneId.of("Asia/Kolkata")
    private val now = ZonedDateTime.of(2026, 12, 11, 22, 30, 0, 0, zone).toInstant().toEpochMilli()

    @Test fun thePicksAreTheMacsFromNow() {
        val picks = Reminders.picks(now, zone)
        assertEquals(listOf("15 min", "30 min", "1 h", "2 h", "4 h", "Tomorrow 9:00"), picks.map { it.first })
        assertEquals(now + 15 * 60_000L, picks[0].second)
        assertEquals(ZonedDateTime.of(2026, 12, 12, 9, 0, 0, 0, zone).toInstant().toEpochMilli(), picks.last().second)
    }

    @Test fun itCameOnceTheBoxFiredIt() {
        fun o(s: String) = Json.parseToJsonElement(s).jsonObject
        assertTrue(Reminders.came(o("""{"reminder":{"at":1,"firedAt":2}}""")))
        assertFalse(Reminders.came(o("""{"reminder":{"at":1}}""")) || Reminders.came(o("""{}""")) || Reminders.came(null))
        assertEquals(1L, Reminders.at(o("""{"reminder":{"at":1}}""")))
    }

    @Test fun itsTimeReadsTodayTomorrowOrItsDay() {
        val today = ZonedDateTime.of(2026, 12, 11, 23, 0, 0, 0, zone).toInstant().toEpochMilli()
        val tomorrow = ZonedDateTime.of(2026, 12, 12, 9, 0, 0, 0, zone).toInstant().toEpochMilli()
        val later = ZonedDateTime.of(2026, 12, 15, 9, 0, 0, 0, zone).toInstant().toEpochMilli()
        assertFalse(Reminders.whenText(today, now, zone).startsWith("tomorrow"))
        assertTrue(Reminders.whenText(tomorrow, now, zone).startsWith("tomorrow "))
        assertTrue(Reminders.whenText(later, now, zone).startsWith("Tue 15 Dec"))
    }
}
