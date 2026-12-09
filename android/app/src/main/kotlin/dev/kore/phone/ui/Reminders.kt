package dev.kore.phone.ui

import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

object Reminders {
    fun picks(now: Long, zone: ZoneId): List<Pair<String, Long>> {
        val t = Instant.ofEpochMilli(now)
        val nine = ZonedDateTime.ofInstant(t, zone).toLocalDate().plusDays(1).atTime(9, 0).atZone(zone).toInstant().toEpochMilli()
        return listOf(
            "15 min" to now + 15 * 60_000L,
            "30 min" to now + 30 * 60_000L,
            "1 h" to now + 3_600_000L,
            "2 h" to now + 2 * 3_600_000L,
            "4 h" to now + 4 * 3_600_000L,
            "Tomorrow 9:00" to nine,
        )
    }

    fun of(chat: JsonObject?): JsonObject? = chat?.get("reminder") as? JsonObject

    fun came(chat: JsonObject?): Boolean = (of(chat)?.get("firedAt") as? JsonPrimitive)?.longOrNull != null

    fun at(chat: JsonObject?): Long? = (of(chat)?.get("at") as? JsonPrimitive)?.longOrNull

    fun whenText(at: Long, now: Long, zone: ZoneId): String {
        val day = ZonedDateTime.ofInstant(Instant.ofEpochMilli(at), zone)
        val today = ZonedDateTime.ofInstant(Instant.ofEpochMilli(now), zone).toLocalDate()
        val time = day.format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))
        return when (day.toLocalDate()) {
            today -> time
            today.plusDays(1) -> "tomorrow $time"
            else -> day.format(DateTimeFormatter.ofPattern("EEE d MMM")) + " " + time
        }
    }
}
