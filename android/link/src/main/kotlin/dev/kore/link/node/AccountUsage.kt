package dev.kore.link.node

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull

object AccountUsage {
    data class Limit(val kind: String, val used: Int, val resetsAt: Long?)

    data class Login(
        val provider: String,
        val login: String,
        val email: String?,
        val active: Boolean,
        val plan: String?,
        val limits: List<Limit>,
    )

    const val FIVE_HOUR = "5h"
    const val WEEK = "7d"

    fun of(snapshot: JsonObject?): List<Login> =
        (snapshot?.get("clis") as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }.flatMap { cli ->
            val provider = cli.str("provider") ?: return@flatMap emptyList()
            (cli["usage"] as? JsonArray).orEmpty().mapNotNull { (it as? JsonObject)?.let { u -> login(provider, u) } }
        }

    fun providers(snapshot: JsonObject?): List<String> =
        (snapshot?.get("clis") as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }.filter { it["usage"] is JsonArray }.mapNotNull { it.str("provider") }

    fun forChat(snapshot: JsonObject?, chat: JsonObject?): Login? {
        val provider = chat?.str("provider") ?: return null
        val mine = of(snapshot).filter { it.provider == provider }
        val named = (chat["controls"] as? JsonObject)?.str("login")
        return named?.let { n -> mine.firstOrNull { it.login == n } } ?: mine.firstOrNull { it.active } ?: mine.singleOrNull()
    }

    private fun login(provider: String, u: JsonObject): Login? {
        val id = u.str("login") ?: return null
        val limits = (u["limits"] as? JsonArray).orEmpty().mapNotNull { l ->
            val o = l as? JsonObject ?: return@mapNotNull null
            val kind = o.str("kind") ?: return@mapNotNull null
            val used = (o["used"] as? JsonPrimitive)?.intOrNull ?: return@mapNotNull null
            Limit(kind, used, (o["resetsAt"] as? JsonPrimitive)?.longOrNull)
        }
        return Login(provider, id, u.str("email"), (u["active"] as? JsonPrimitive)?.booleanOrNull == true, u.str("plan"), limits)
    }
}
