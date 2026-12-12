package dev.kore.phone.ui

import dev.kore.link.node.AccountUsage
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

object UsageMeters {
    enum class Level { NORMAL, NEAR, AT }

    const val NEAR = 80
    const val AT = 100

    data class Meter(val kind: String, val label: String, val pct: Int, val level: Level, val resetsAt: Long?)

    data class Row(
        val provider: String,
        val login: String,
        val name: String,
        val plan: String?,
        val active: Boolean,
        val meters: List<Meter>,
        val note: String?,
        val noteLevel: Level,
    )

    fun level(pct: Int): Level = when {
        pct >= AT -> Level.AT
        pct >= NEAR -> Level.NEAR
        else -> Level.NORMAL
    }

    fun label(kind: String): String = when (kind) {
        AccountUsage.FIVE_HOUR -> "5 h"
        AccountUsage.WEEK -> "Week"
        else -> kind
    }

    fun meter(limit: AccountUsage.Limit, now: Long): Meter {
        val reset = limit.resetsAt?.takeIf { it > now }
        val pct = if (limit.resetsAt != null && reset == null) 0 else limit.used.coerceAtLeast(0)
        return Meter(limit.kind, label(limit.kind), pct, level(pct), reset)
    }

    fun time(at: Long, now: Long, zone: ZoneId = ZoneId.systemDefault(), clock: DateTimeFormatter = DateTimeFormatter.ofPattern("h:mm a", Locale.getDefault())): String {
        val t = Instant.ofEpochMilli(at).atZone(zone)
        val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
        val c = clock.format(t)
        return if (t.toLocalDate() == today) c else DateTimeFormatter.ofPattern("EEE", clock.locale).format(t) + " " + c
    }

    fun note(meters: List<Meter>, now: Long, time: (Long) -> String = { time(it, now) }): Pair<String?, Level> {
        val full = meters.filter { it.level == Level.AT }
        if (full.isNotEmpty()) {
            val at = full.mapNotNull { it.resetsAt }.maxOrNull() ?: return "Limit reached" to Level.AT
            return "resets ${time(at)}" to Level.AT
        }
        val top = meters.filter { it.resetsAt != null }.maxWithOrNull(compareBy<Meter> { it.pct }.thenBy { it.kind == AccountUsage.WEEK }) ?: return null to Level.NORMAL
        return "${top.label} resets ${time(top.resetsAt!!)}" to top.level
    }

    fun row(login: AccountUsage.Login, now: Long, time: (Long) -> String = { time(it, now) }): Row {
        val meters = listOf(AccountUsage.FIVE_HOUR, AccountUsage.WEEK).mapNotNull { k -> login.limits.firstOrNull { it.kind == k }?.let { meter(it, now) } }
        val (note, level) = note(meters, now, time)
        val name = login.email ?: if (login.login == "main") "Main" else login.login
        return Row(login.provider, login.login, name, login.plan, login.active, meters, note, level)
    }

    fun rows(snapshot: kotlinx.serialization.json.JsonObject?, now: Long, time: (Long) -> String = { time(it, now) }): List<Row> =
        AccountUsage.of(snapshot).map { row(it, now, time) }

    fun forChat(snapshot: kotlinx.serialization.json.JsonObject?, chat: kotlinx.serialization.json.JsonObject?, now: Long, time: (Long) -> String = { time(it, now) }): Row? =
        AccountUsage.forChat(snapshot, chat)?.let { row(it, now, time) }

    fun spoken(row: Row, cli: String): String =
        (listOf(cli, row.name) + listOfNotNull(row.plan) + row.meters.map { "${it.label} ${it.pct} %" } + listOfNotNull(row.note ?: "not read yet")).joinToString(", ")
}
