package dev.kore.link.trust

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

data class ServiceApproval(
    val name: String,
    val machine: UUID,
    val to: String?,
    val from: String?,
    val passHash: String,
    val made: Long,
    val by: UUID,
) {
    val preimage: ByteArray
        get() = ByteArrayOutputStream().apply {
            write(LABEL.toByteArray(Charsets.UTF_8))
            for (value in listOf(name, machine.toString().lowercase(), to, from, passHash, by.toString().lowercase())) {
                if (value == null) {
                    write(ByteBuffer.allocate(4).putInt(-1).array())
                } else {
                    val bytes = value.toByteArray(Charsets.UTF_8)
                    write(ByteBuffer.allocate(4).putInt(bytes.size).array())
                    write(bytes)
                }
            }
            write(ByteBuffer.allocate(8).putLong(made).array())
        }.toByteArray()

    val digest: ByteArray get() = Prefixed.sha256(preimage)

    fun verify(signature: ByteArray, key: ByteArray): Boolean = IdentityProof.verify(signature, digest, key)

    companion object {
        const val LABEL = "kore.service-approval.v1"
        val UNSIGNED: UUID = UUID(0, 0)

        fun fromJson(o: JsonObject): ServiceApproval? = runCatching {
            ServiceApproval(
                name = o.s("name")!!,
                machine = UUID.fromString(o.s("machine")!!),
                to = o.s("to"),
                from = o.s("from"),
                passHash = o.s("passHash")!!,
                made = (o["made"] as JsonPrimitive).longOrNull!!,
                by = o.s("by")?.let(UUID::fromString) ?: UNSIGNED,
            )
        }.getOrNull()
    }
}

private fun JsonObject.s(k: String) = (this[k] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

object ServiceWire {
    const val ASK = "service.ask"
    const val ANSWER = "service.answer"
    private const val MOST = 512

    data class Ask(
        val id: String,
        val approval: ServiceApproval,
        val toTitle: String?,
        val machineName: String,
        val replaces: Boolean,
    ) {
        fun signed(me: UUID): ServiceApproval = approval.copy(by = me)

        companion object {
            fun fromJson(o: JsonObject): Ask? = runCatching {
                if (o.s("t") != ASK) return null
                val approval = ServiceApproval.fromJson(o["approval"] as JsonObject) ?: return null
                val id = o.s("id")!!
                val fields = listOfNotNull(id, approval.name, approval.to, approval.from, o.s("toTitle"), o.s("machineName"))
                if (id.isEmpty() || id.length > 64 || fields.any { it.length > MOST }) return null
                Ask(id, approval, o.s("toTitle"), o.s("machineName") ?: "", (o["replaces"] as? JsonPrimitive)?.booleanOrNull ?: false)
            }.getOrNull()
        }
    }

    data class Card(val title: String, val note: String, val facts: List<Triple<String, String, Boolean>>)

    fun card(ask: Ask): Card {
        val a = ask.approval
        val machine = ask.machineName.ifBlank { "your device" }
        val to = a.to?.let { id -> ask.toTitle?.let { "\u201C$it\u201D" } ?: "chat ${shortId(id)}" } ?: "any chat"
        val from = a.from?.let { " from $it" } ?: " from any program"
        val note = "Sends messages into $to on $machine$from, as any chat may. " +
            if (ask.replaces) "It replaces the service of that name: its old pass stops." else "Revoke it there any time."
        val facts = listOf(
            Triple("Sends to", a.to?.let { id -> ask.toTitle?.let { "\u201C$it\u201D" } ?: shortId(id) } ?: "Any chat", false),
            Triple("From", a.from ?: "Any program", a.from != null),
            Triple("On", machine, false),
        ) + if (ask.replaces) listOf(Triple("Replaces", "The service of that name", false)) else emptyList()
        return Card("Allow service ${a.name}?", note, facts)
    }

    fun shortId(id: String): String {
        val parts = id.split("-")
        val v7 = parts.map { it.length } == listOf(8, 4, 4, 4, 12) && parts.all { p -> p.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' } } &&
            parts[2].first() == '7'
        return if (v7) id.lowercase().replace("-", "").takeLast(8) else id.take(8).lowercase()
    }

    fun answer(id: String, by: UUID?, signature: ByteArray?): JsonObject = buildJsonObject {
        put("t", ANSWER)
        put("id", id)
        if (by != null && signature != null) {
            put("by", by.toString())
            put("signature", Base64.getEncoder().encodeToString(signature))
        }
    }

    fun over(o: JsonObject): String? = if (o.s("t") == ANSWER && o["by"].let { it == null || it is kotlinx.serialization.json.JsonNull }) o.s("id") else null

    data class Over(val id: String, val ok: Boolean?, val line: String?)

    fun overOf(o: JsonObject): Over? {
        val id = over(o) ?: return null
        val ok = (o["ok"] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { !it.isString }?.content?.toBooleanStrictOrNull()
        return Over(id, ok, o.s("line")?.take(MOST))
    }
}
