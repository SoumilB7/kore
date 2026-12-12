package dev.kore.link.trust

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.time.Instant
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject

class KeyHandover(val device: UUID, val oldKey: ByteArray, val newKey: ByteArray,  val at: Long) {
    val preimage: ByteArray
        get() = ByteArrayOutputStream().apply {
            write(LABEL.toByteArray(Charsets.UTF_8))
            write(ByteBuffer.allocate(16).putLong(device.mostSignificantBits).putLong(device.leastSignificantBits).array())
            for (key in listOf(oldKey, newKey)) {
                write(ByteBuffer.allocate(4).putInt(key.size).array())
                write(key)
            }
            write(ByteBuffer.allocate(8).putLong(at).array())
        }.toByteArray()

    val digest: ByteArray get() = Prefixed.sha256(preimage)

    companion object {
        const val LABEL = "kore.key-handover.v1"
        const val SKEW_S = 5 * 60L
    }
}

object Rekey {
    const val ASK = "device.rekey"
    const val CHANGED = "device.keyChanged"
    const val RESULT = "device.rekey.result"
    const val CAP = "device.rekey"
    const val BYE = "rekeyed"

    class Ask(val id: String, val handover: KeyHandover, val oldSig: ByteArray, val newSig: ByteArray) {
        companion object {
            fun fromJson(o: JsonObject): Ask? = runCatching {
                if (o.s("t") != ASK) return null
                val h = o["handover"]!!.jsonObject
                Ask(
                    id = o.s("id")!!,
                    handover = KeyHandover(
                        device = UUID.fromString(h.s("device")!!),
                        oldKey = b64(h.s("oldKey")!!),
                        newKey = b64(h.s("newKey")!!),
                        at = Instant.parse(h.s("at")!!).epochSecond,
                    ),
                    oldSig = b64(o.s("oldSig")!!),
                    newSig = b64(o.s("newSig")!!),
                )
            }.getOrNull()

            private fun JsonObject.s(k: String) = (this[k] as? JsonPrimitive)?.contentOrNull
            private fun b64(s: String): ByteArray = Base64.getDecoder().decode(s)
        }
    }

    sealed class Refusal(val line: String) {
        data object NotThatDevice : Refusal("A key handover only from the device itself.")
        data object UnknownDevice : Refusal("This device isn't in the book.")
        data object NotTheCurrentKey : Refusal("The handover's old key isn't the one on record.")
        data object BadSignature : Refusal("The handover's signatures don't check.")
        data class ClockOff(val by: Long) :
            Refusal("This Mac's clock is off by ${(Math.abs(by) + 59) / 60} min ${if (by > 0) "ahead" else "behind"}; set it right and try again.")
        data object KeyInUse : Refusal("Another device already has that key.")
        data object OwnerNeeded : Refusal("This Mac's key already moved once: pair this phone again to change it.")
    }

    sealed class Verdict {
        data object Swap : Verdict()
        data object Already : Verdict()
        data class Refused(val why: Refusal) : Verdict()
    }

    fun check(ask: Ask, proven: UUID?, records: List<Device>, nowS: Long): Verdict {
        val h = ask.handover
        if (proven == null || proven != h.device) return Verdict.Refused(Refusal.NotThatDevice)
        val record = records.firstOrNull { it.id == h.device } ?: return Verdict.Refused(Refusal.UnknownDevice)
        val digest = h.digest
        if (!IdentityProof.verify(ask.oldSig, digest, h.oldKey) || !IdentityProof.verify(ask.newSig, digest, h.newKey) ||
            h.oldKey.contentEquals(h.newKey)
        ) return Verdict.Refused(Refusal.BadSignature)
        if (record.identityKey.contentEquals(h.newKey)) return Verdict.Already
        if (record.enclaveKey == true) return Verdict.Refused(Refusal.OwnerNeeded)
        if (!record.identityKey.contentEquals(h.oldKey)) return Verdict.Refused(Refusal.NotTheCurrentKey)
        val off = h.at - nowS
        if (Math.abs(off) > KeyHandover.SKEW_S) return Verdict.Refused(Refusal.ClockOff(off))
        if (records.any { it.id != h.device && it.identityKey.contentEquals(h.newKey) }) return Verdict.Refused(Refusal.KeyInUse)
        return Verdict.Swap
    }
}
