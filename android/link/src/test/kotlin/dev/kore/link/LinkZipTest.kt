package dev.kore.link

import dev.kore.link.Fixtures.a
import dev.kore.link.Fixtures.o
import dev.kore.link.Fixtures.s
import dev.kore.link.net.LinkZip
import dev.kore.link.net.NetControl
import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** `zip.json`: the link's frame compression (0.3.14) as the Mac and kore-host write it, read and written here. */
class LinkZipTest {
    private val f = Fixtures.json("zip.json")

    @Test fun theSharedFixtureReadsBothWays() {
        assertEquals("1f", f.s("marker"))
        assertEquals(LinkZip.THRESHOLD.toString(), f.s("threshold"))
        assertEquals(LinkZip.CAP, f.s("cap"))
        assertEquals(LinkZip.CAPS_TYPE, f.s("capsType"))
        assertArrayEquals(f.s("capsMessage").toByteArray(), LinkZip.capsMessage)
        for (one in f.a("cases")) {
            val json = Fixtures.b64(one.s("json"))
            val packed = Fixtures.b64(one.s("packed"))
            assertArrayEquals(one.s("name"), json, LinkZip.unpack(packed))
            val mine = LinkZip.pack(json)
            assertArrayEquals(json, LinkZip.unpack(mine))
            if (json.size > LinkZip.THRESHOLD) {
                assertTrue("${json.size} -> ${mine.size}", LinkZip.isPacked(mine) && mine.size * 4 < json.size)
            } else {
                assertArrayEquals(json, mine)
                assertArrayEquals(json, packed)
            }
        }
    }

    @Test fun aBombOrABrokenFrameIsRefused() {
        val bomb = f.o("bomb")
        assertThrows(LinkZip.Unreadable::class.java) { LinkZip.unpack(Fixtures.b64(bomb.s("packed")), max = 256 shl 10) }
        assertEquals(bomb.s("inflated").toInt(), LinkZip.unpack(Fixtures.b64(bomb.s("packed")), max = 2 shl 20).size)
        assertThrows(LinkZip.Unreadable::class.java) { LinkZip.unpack(Fixtures.b64(f.s("corrupt"))) }
        val random = ByteArray(4096) { (it * 7919 % 251).toByte() }.also { java.util.Random(4).nextBytes(it) }
        assertArrayEquals(random, LinkZip.pack(random))
    }

    /** The KoreNet hello says it before the node's welcome; one from before says nothing (the key absent). */
    @Test fun theHelloSaysItReadsThem() {
        val hello = NetControl.Hello("link", UUID(1, 2), ByteArray(32), ByteArray(64), 1L shl 20, linkCaps = listOf(LinkZip.CAP))
        val json = hello.toJson()
        assertEquals("[\"deflate\"]", json["linkCaps"].toString())
        assertEquals(listOf(LinkZip.CAP), (NetControl.decode(hello.encoded()) as NetControl.Hello).linkCaps)
        val before = hello.copy(linkCaps = null)
        assertTrue(before.toJson()["linkCaps"] == null && (NetControl.decode(before.encoded()) as NetControl.Hello).linkCaps == null)
    }
}
