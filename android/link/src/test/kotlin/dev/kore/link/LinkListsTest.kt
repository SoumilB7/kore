package dev.kore.link

import dev.kore.link.net.NetControl
import dev.kore.link.node.NodeClient
import java.util.UUID
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

/**
 * 0.3.13 (the owner: flaky wifi, few bytes): a box sends each "/" list once per link and names
 * it by hash after; the phone says in its hello which it holds, and fills each chat's list in.
 */
class LinkListsTest {
    private val list = buildJsonArray { add(buildJsonObject { put("name", "review"); put("kind", "command") }) }

    private fun chat(id: String, hash: String?, commands: JsonArray?) = buildJsonObject {
        put("id", id)
        hash?.let { put("commandsHash", it) }
        commands?.let { put("commands", it) }
    }

    private fun snapshot(vararg chats: JsonObject) = JsonObject(mapOf("t" to JsonPrimitive("snapshot"), "chats" to JsonArray(chats.toList())))

    @Test fun aListThatCameOnceFillsTheChatsThatNameIt() {
        val kept = HashMap<String, JsonArray>()
        val first = NodeClient.withLists(snapshot(chat("a", "h1", list), chat("b", "h1", null)), kept)
        assertEquals(list, kept["h1"])
        val b = (first["chats"] as JsonArray)[1] as JsonObject
        assertEquals(list, b["commands"])
        // A later delta naming it only.
        val delta = NodeClient.withLists(snapshot(chat("c", "h1", null)), kept)
        assertEquals(list, ((delta["chats"] as JsonArray)[0] as JsonObject)["commands"])
    }

    @Test fun anOlderBoxsMetasPassAsTheyCame() {
        val kept = HashMap<String, JsonArray>()
        val message = snapshot(chat("a", null, list))
        assertSame(message, NodeClient.withLists(message, kept))
        assertEquals(0, kept.size)
    }

    @Test fun theHelloSaysTheListsAndSaysNothingWithoutThem() {
        val hello = NetControl.Hello("link", UUID.randomUUID(), ByteArray(32), ByteArray(64), 8, commandLists = listOf("h1", "h2"))
        val back = NetControl.decode(hello.encoded()) as NetControl.Hello
        assertEquals(listOf("h1", "h2"), back.commandLists)
        val plain = NetControl.Hello("link", UUID.randomUUID(), ByteArray(32), ByteArray(64), 8)
        assertNull((NetControl.decode(plain.encoded()) as NetControl.Hello).commandLists)
        assertNull(plain.toJson()["commandLists"])
    }
}
