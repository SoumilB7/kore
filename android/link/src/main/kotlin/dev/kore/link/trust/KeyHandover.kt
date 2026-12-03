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

/**
 * A device moving to a new identity key without pairing again (RC1; KoreTrust's `KeyHandover`):
 * its old key and its new one both sign the same statement, sent over a session the device
 * proved with the old key. The phone takes it for a Mac it pinned.
 */
class KeyHandover(val device: UUID, val oldKey: ByteArray, val newKey: ByteArray, /** Unix seconds. */ val at: Long) {
    /**
     * "kore.key-handover.v1", the device id's 16 bytes, oldKey and newKey each after a 4-byte
     * big-endian length, `at` as big-endian int64.
     */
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

    /** What both keys sign (each signature hashes it with SHA-256 again, as every identity proof does). */
    val digest: ByteArray get() = Prefixed.sha256(preimage)

    companion object {
        const val LABEL = "kore.key-handover.v1"
        /** How far `at` may sit from this phone's clock. */
        const val SKEW_S = 5 * 60L
    }
}

/** `device.rekey` and its answer. */
object Rekey {
    const val ASK = "device.rekey"
    /** A box (or Mac) telling its owner devices a Mac's key changed there. */
    const val CHANGED = "device.keyChanged"
    const val RESULT = "device.rekey.result"
    /** The cap this phone lists: it takes `device.rekey`. */
    const val CAP = "device.rekey"
    const val BYE = "rekeyed"

    class Ask(val id: String, val handover: KeyHandover, val oldSig: ByteArray, val newSig: ByteArray) {
        companion object {
            /** `{"t":"device.rekey",…}`; null for any other or a malformed one. */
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

    /** Why a handover isn't taken, each one line the Mac shows as it stands. */
    sealed class Refusal(val line: String) {
        data object NotThatDevice : Refusal("A key handover only from the device itself.")
        data object UnknownDevice : Refusal("This device isn't in the book.")
        data object NotTheCurrentKey : Refusal("The handover's old key isn't the one on record.")
        data object BadSignature : Refusal("The handover's signatures don't check.")
        /** `at` is [by] seconds from this phone's clock (positive: ahead). */
        data class ClockOff(val by: Long) :
            Refusal("This Mac's clock is off by ${(Math.abs(by) + 59) / 60} min ${if (by > 0) "ahead" else "behind"}; set it right and try again.")
        data object KeyInUse : Refusal("Another device already has that key.")
        /** The pinned key moved once already, or is an enclave key (R1-N1): only pairing again changes it. */
        data object OwnerNeeded : Refusal("This Mac's key already moved once: pair this phone again to change it.")
    }

    sealed class Verdict {
        /** Take it: the record's key becomes `newKey`. */
        data object Swap : Verdict()
        /** The record holds `newKey` already: ok again, nothing to change. */
        data object Already : Verdict()
        data class Refused(val why: Refusal) : Verdict()
    }

    /** What the phone does with [ask] from its book alone; [proven] is the device its session proved. */
    fun check(ask: Ask, proven: UUID?, records: List<Device>, nowS: Long): Verdict {
        val h = ask.handover
        if (proven == null || proven != h.device) return Verdict.Refused(Refusal.NotThatDevice)
        val record = records.firstOrNull { it.id == h.device } ?: return Verdict.Refused(Refusal.UnknownDevice)
        val digest = h.digest
        if (!IdentityProof.verify(ask.oldSig, digest, h.oldKey) || !IdentityProof.verify(ask.newSig, digest, h.newKey) ||
            h.oldKey.contentEquals(h.newKey)
        ) return Verdict.Refused(Refusal.BadSignature)
        if (record.identityKey.contentEquals(h.newKey)) return Verdict.Already
        // Once only, from a file key: an enclave key never moves this way.
        if (record.enclaveKey == true) return Verdict.Refused(Refusal.OwnerNeeded)
        if (!record.identityKey.contentEquals(h.oldKey)) return Verdict.Refused(Refusal.NotTheCurrentKey)
        val off = h.at - nowS
        if (Math.abs(off) > KeyHandover.SKEW_S) return Verdict.Refused(Refusal.ClockOff(off))
        if (records.any { it.id != h.device && it.identityKey.contentEquals(h.newKey) }) return Verdict.Refused(Refusal.KeyInUse)
        return Verdict.Swap
    }
}
