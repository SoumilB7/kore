package dev.kore.link

import dev.kore.link.Fixtures.hex
import dev.kore.link.Fixtures.o
import dev.kore.link.Fixtures.s
import dev.kore.link.trust.IdentityProof
import dev.kore.link.trust.ServiceApproval
import dev.kore.link.trust.ServiceWire
import dev.kore.link.trust.SoftwareIdentity
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** service.json on the phone: the same bytes as KoreTrust's `ServiceApproval`, the same signature, the same card. */
class ServiceApprovalTest {
    private val fixture = Fixtures.json("service.json")
    private val raiseFixture = Fixtures.json("raise.json").o("raiseKey")
    private val by = UUID.fromString(fixture.s("by"))
    private val raiseKey = Base64.getDecoder().decode(fixture.s("raiseKey"))
    private fun case(name: String) = fixture.o("cases").o(name)
    private fun ask(name: String) = ServiceWire.Ask.fromJson(case(name).o("ask"))!!

    @Test fun theFixturesBytesComeOutTheSame() {
        for (name in listOf("full", "open")) {
            val ask = ask(name)
            assertEquals(ServiceApproval.UNSIGNED, ask.approval.by)
            val signed = ask.signed(by)
            assertEquals(name, case(name).s("preimage"), signed.preimage.toHex())
            assertEquals(name, case(name).s("digest"), signed.digest.toHex())
            // Swift's (here, the generator's) signature checks; one field changed, it doesn't.
            val sig = Base64.getDecoder().decode(case(name).s("sig"))
            assertTrue(name, signed.verify(sig, raiseKey))
            assertFalse(name, signed.copy(made = signed.made + 1).verify(sig, raiseKey))
            assertFalse(name, ask.approval.verify(sig, raiseKey))
        }
        assertEquals(null, ask("open").approval.to)
        assertEquals("/usr/local/bin/watch-ci", ask("full").approval.from)
    }

    /** The phone's kore_raise key (the fixture's) signs what a box or Mac checks, and its answer is the fixture's shape. */
    @Test fun thePhonesSignatureAndAnswerAreWhatTheMachineTakes() {
        val raise = SoftwareIdentity.fromScalar(hex(raiseFixture.s("privateKey")))
        assertArrayEquals(raiseKey, raise.publicKey)
        val ask = ask("full")
        val sig = raise.sign(ask.signed(by).digest)
        assertTrue(IdentityProof.verify(sig, ask.signed(by).digest, raiseKey))
        val answer = ServiceWire.answer(ask.id, by, sig)
        val want = case("full").o("answer")
        assertEquals(want.keys, answer.keys)
        assertEquals(want.s("t"), answer.s("t"))
        assertEquals(want.s("id"), answer.s("id"))
        assertEquals(want.s("by"), answer.s("by"))
        // A Deny: no `by`, no signature, as Swift's encoder leaves them out.
        assertEquals(setOf("t", "id"), ServiceWire.answer(ask.id, null, null).keys)
    }

    @Test fun overIsAnAnswerWithoutBy() {
        assertEquals("s7", ServiceWire.over(fixture.o("over")))
        assertNull(ServiceWire.over(case("full").o("answer")))
        assertNull(ServiceWire.over(buildJsonObject { put("t", "service.ask"); put("id", "s7") }))
    }

    @Test fun anotherMessageOrAMalformedOneIsNotAnAsk() {
        val good = case("full").o("ask")
        assertNull(ServiceWire.Ask.fromJson(buildJsonObject { put("t", "devices.set") }))
        assertNull(ServiceWire.Ask.fromJson(JsonObject(good - "approval")))
        assertNull(ServiceWire.Ask.fromJson(JsonObject(good + ("id" to JsonPrimitive("x".repeat(65))))))
        val badMachine = JsonObject(good.o("approval") + ("machine" to JsonPrimitive("not-a-uuid")))
        assertNull(ServiceWire.Ask.fromJson(JsonObject(good + ("approval" to badMachine))))
        val noHash = JsonObject(good.o("approval") - "passHash")
        assertNull(ServiceWire.Ask.fromJson(JsonObject(good + ("approval" to noHash))))
    }

    /** The card says what the Mac's card says: what it sends into, from what, where, and a replace. */
    @Test fun theCardsWords() {
        val full = ServiceWire.card(ask("full"))
        assertEquals("Allow service ci-watch?", full.title)
        assertEquals(
            "Sends messages into “Build “nightly”” on mybox from /usr/local/bin/watch-ci, as any chat may. It replaces the service of that name: its old pass stops.",
            full.note,
        )
        assertEquals(
            listOf(
                Triple("Sends to", "“Build “nightly””", false), Triple("From", "/usr/local/bin/watch-ci", true),
                Triple("On", "mybox", false), Triple("Replaces", "The service of that name", false),
            ),
            full.facts,
        )
        val open = ServiceWire.card(ask("open"))
        assertEquals("Sends messages into any chat on mybox from any program, as any chat may. Revoke it there any time.", open.note)
        assertEquals(listOf("Any chat", "Any program", "mybox"), open.facts.map { it.second })
        // A chat named by id alone: its short id, a UUIDv7's last 8.
        val untitled = ask("full").copy(toTitle = null)
        assertEquals("Sends to" to "3a4b5c6d", ServiceWire.card(untitled).facts[0].let { it.first to it.second })
        assertEquals("0123abcd", ServiceWire.shortId("0123ABCD-ffff"))
    }

    private fun ByteArray.toHex() = joinToString("") { "%02x".format(it) }
}
