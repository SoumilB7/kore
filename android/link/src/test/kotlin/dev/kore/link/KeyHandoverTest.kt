package dev.kore.link

import dev.kore.link.Fixtures.hex
import dev.kore.link.Fixtures.o
import dev.kore.link.Fixtures.s
import dev.kore.link.trust.Device
import dev.kore.link.trust.KeyHandover
import dev.kore.link.trust.Rekey
import dev.kore.link.trust.SoftwareIdentity
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** rekey.json on the phone (RC1): the same bytes as KoreTrust, and what its book takes or refuses. */
class KeyHandoverTest {
    private val fixture = Fixtures.json("rekey.json")
    private val bind = Fixtures.json("bind.json")
    private val oldKey = SoftwareIdentity.fromScalar(hex(bind.o("client").s("privateKey"))).publicKey
    private val ask = Rekey.Ask.fromJson(fixture.o("ask"))!!
    private val device = ask.handover.device
    private val at = (fixture["atSeconds"] as JsonPrimitive).content.toLong()
    private fun book(key: ByteArray = oldKey) = listOf(mac(device).copy(identityKey = key), box())

    @Test fun theFixturesBytesComeOutTheSame() {
        assertEquals(fixture.s("preimage"), ask.handover.preimage.toHex())
        assertEquals(fixture.s("digest"), ask.handover.digest.toHex())
        assertEquals(at, ask.handover.at)
        assertEquals(fixture.s("skewSeconds").toLong(), KeyHandover.SKEW_S)
    }

    @Test fun aPinnedMacsHandoverIsTaken() {
        assertEquals(Rekey.Verdict.Swap, Rekey.check(ask, device, book(), at + 60))
        assertEquals(Rekey.Verdict.Already, Rekey.check(ask, device, book(ask.handover.newKey), at))
    }

    @Test fun onlyFromThatMacOverItsOwnSession() {
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.NotThatDevice), Rekey.check(ask, UUID.randomUUID(), book(), at))
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.NotThatDevice), Rekey.check(ask, null, book(), at))
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.UnknownDevice), Rekey.check(ask, device, listOf(box()), at))
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.NotTheCurrentKey), Rekey.check(ask, device, book(ByteArray(91) { 9 }), at))
    }

    @Test fun aChangedFieldOrForeignSignatureIsRefused() {
        val moved = Rekey.Ask(ask.id, KeyHandover(device, ask.handover.oldKey, ask.handover.newKey, at + 1), ask.oldSig, ask.newSig)
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.BadSignature), Rekey.check(moved, device, book(), at))
        val stranger = SoftwareIdentity.fresh()
        val forged = Rekey.Ask(ask.id, ask.handover, ask.oldSig, stranger.sign(ask.handover.digest))
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.BadSignature), Rekey.check(forged, device, book(), at))
    }

    @Test fun aClockOffByMoreThanFiveMinutesSaysSo() {
        assertEquals(Rekey.Verdict.Swap, Rekey.check(ask, device, book(), at - 300))
        val off = Rekey.check(ask, device, book(), at - 301)
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.ClockOff(301)), off)
        assertEquals("This Mac's clock is off by 6 min ahead; set it right and try again.", Rekey.Refusal.ClockOff(301).line)
        assertEquals("This Mac's clock is off by 60 min behind; set it right and try again.", Rekey.Refusal.ClockOff(-3600).line)
    }

    /** R1-N1: a pin marked an enclave key (the Mac said so, or after its one handover) never moves this way. */
    @Test fun anEnclaveMarkedPinTakesNoHandover() {
        val marked = listOf(mac(device).copy(identityKey = oldKey, enclaveKey = true), box())
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.OwnerNeeded), Rekey.check(ask, device, marked, at))
        // A pin from before 0.3.12, or one the Mac said was a file key: once.
        assertEquals(Rekey.Verdict.Swap, Rekey.check(ask, device, listOf(mac(device).copy(identityKey = oldKey, enclaveKey = false)), at))
        assertEquals(Rekey.Verdict.Swap, Rekey.check(ask, device, book(), at))
        // The mark and this phone's own note survive the book on disk; the note never goes on the wire.
        val kept = mac(device).copy(enclaveKey = true, keyChangedAt = 42L)
        assertEquals(true, Device.fromJson(kept.toJson())?.enclaveKey)
        assertEquals(null, Device.fromJson(kept.toJson())?.keyChangedAt)
        assertEquals(42L, Device.fromJson(kept.toJson(local = true))?.keyChangedAt)
    }

    @Test fun aKeyAnotherDeviceHoldsIsRefused() {
        val taken = listOf(mac(device).copy(identityKey = oldKey), box().copy(identityKey = ask.handover.newKey))
        assertEquals(Rekey.Verdict.Refused(Rekey.Refusal.KeyInUse), Rekey.check(ask, device, taken, at))
    }

    @Test fun anotherMessageOrAMalformedOneIsNotAnAsk() {
        assertNull(Rekey.Ask.fromJson(buildJsonObject { put("t", "devices.set") }))
        val noSig = JsonObject(fixture.o("ask") - "newSig")
        assertNull(Rekey.Ask.fromJson(noSig))
        assertEquals(ask.oldSig.toList(), Base64.getDecoder().decode(fixture.o("ask").s("oldSig")).toList())
    }

    private fun ByteArray.toHex() = joinToString("") { "%02x".format(it) }
}
