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

/**
 * A service's approval (KoreTrust's `ServiceApproval`; the owner, 2026-12-06: a pass is made only
 * by the owner's Allow, on a Mac or the phone): what a machine (a box, a Mac) asks its owner to
 * allow. The phone sets [by] to its own id and signs [digest] with `kore_raise`, its fingerprint
 * key; the machine keeps the pass only when that signature checks against the key its book holds.
 */
data class ServiceApproval(
    val name: String,
    /** The machine the service works on (the one asking). */
    val machine: UUID,
    /** The one chat it may send to (a box chat's id, a Mac chat's CLI session id); null: any chat. */
    val to: String?,
    /** The program it sends from; null: any program. */
    val from: String?,
    /** SHA-256 of its pass, hex (the pass never leaves the machine). */
    val passHash: String,
    /** Unix seconds. */
    val made: Long,
    /** The owner device that allows it (the null UUID until answered). */
    val by: UUID,
) {
    /**
     * "kore.service-approval.v1", then name, machine, to, from, passHash and by (UUIDs lowercase),
     * each after a 4-byte big-endian length (an absent one as 0xFFFFFFFF), then `made` as
     * big-endian int64.
     */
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

    /** What the device signs (each signature hashes it again, as every identity proof does). */
    val digest: ByteArray get() = Prefixed.sha256(preimage)

    /** Whether [signature] (DER) is [key]'s (SPKI DER) over this approval. */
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

/** A service's approval on the link (KoreTrust's `ServiceWire`): the machine asks, one owner device answers. */
object ServiceWire {
    const val ASK = "service.ask"
    const val ANSWER = "service.answer"
    /** Longest name, id or field the card takes: anything longer isn't an ask. */
    private const val MOST = 512

    /** Machine → owner device: show the Allow card for [approval]. */
    data class Ask(
        val id: String,
        val approval: ServiceApproval,
        /** The chat `to` names, by its title then. */
        val toTitle: String?,
        /** The asking machine's name. */
        val machineName: String,
        /** It replaces a service of that name (the old pass stops). */
        val replaces: Boolean,
    ) {
        /** What this phone signs when it allows it: the approval with [me] as `by`. */
        fun signed(me: UUID): ServiceApproval = approval.copy(by = me)

        companion object {
            /** `{"t":"service.ask",…}`; null for any other or a malformed one. */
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

    /**
     * The Allow card's words, as Kore's card on the Mac says them (`serviceCard`, `cardNote`):
     * a title, one note, and the facts (name, value, mono).
     */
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

    /** Kore's short id (AgentTools' `ShortID.of`): a UUIDv7's last 8 hex letters, any other id's first 8. */
    fun shortId(id: String): String {
        val parts = id.split("-")
        val v7 = parts.map { it.length } == listOf(8, 4, 4, 4, 12) && parts.all { p -> p.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' } } &&
            parts[2].first() == '7'
        return if (v7) id.lowercase().replace("-", "").takeLast(8) else id.take(8).lowercase()
    }

    /** Owner device → machine: allowed (its id and the signature) or not (neither). */
    fun answer(id: String, by: UUID?, signature: ByteArray?): JsonObject = buildJsonObject {
        put("t", ANSWER)
        put("id", id)
        if (by != null && signature != null) {
            put("by", by.toString())
            put("signature", Base64.getEncoder().encodeToString(signature))
        }
    }

    /** A machine's `service.answer` to this phone: the ask [id] is over (answered elsewhere, timed out, gone). */
    fun over(o: JsonObject): String? = if (o.s("t") == ANSWER && o["by"].let { it == null || it is kotlinx.serialization.json.JsonNull }) o.s("id") else null
}
