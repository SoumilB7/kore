package dev.kore.link

import dev.kore.link.node.Control
import org.junit.Assert.assertEquals
import org.junit.Test

/** Control's builders give link 1.11's command bodies. */
class ControlTest {
    @Test fun basics() {
        assertEquals("""{"type":"chat.send","chatId":"c","text":"hi","blobs":["b1"]}""", Control.send("c", "hi", listOf("b1")).toString())
        assertEquals("""{"type":"chat.answer","chatId":"c","cardId":"k","action":"allow","digest":"d","answers":{"q":["a"]}}""",
            Control.answer("c", "k", "allow", "d", mapOf("q" to listOf("a"))).toString())
        assertEquals("""{"type":"chat.new","folder":"/srv/app","provider":"codex"}""", Control.newChatInFolder("/srv/app", "codex").toString())
        assertEquals("""{"type":"chat.new","windowId":"w","provider":"claude"}""", Control.newChat("w", "claude").toString())
        assertEquals("""{"type":"window.open","windowId":"w_box"}""", Control.windowShow("w_box").toString())
        assertEquals("""{"type":"window.close","windowId":"w_box"}""", Control.windowClose("w_box").toString())
        assertEquals("""{"t":"presence","onScreen":true,"chatId":"c"}""", Control.presence(true, "c").toString())
        assertEquals("""{"t":"presence","onScreen":false}""", Control.presence(false, null).toString())
        assertEquals("""{"t":"cmd","id":"1","cmd":{"type":"chat.stop","chatId":"c"}}""", Control.envelope("1", Control.stop("c")).toString())
    }

    /** S6: a box chat's reminder at an instant (its zone for the label), or cleared. */
    @Test fun aReminderIsSetAtAnInstantOrCleared() {
        assertEquals("""{"type":"chat.reminder","chatId":"c","reminder":{"at":4000000000000,"zone":"Asia/Kolkata"}}""",
            Control.reminder("c", 4_000_000_000_000L, zone = "Asia/Kolkata").toString())
        assertEquals("""{"type":"chat.reminder","chatId":"c"}""", Control.reminder("c", null).toString())
        assertEquals("""{"type":"tab.move","windowId":"w","tabId":"chat:c","index":2}""", Control.tabMove("w", "chat:c", 2).toString())
        assertEquals("""{"type":"window.reopen"}""", Control.windowReopen().toString())
    }

    /** S6c2: a box chat seen up to an attention id; a board closed, its chats back to tabs. */
    @Test fun aChatIsAckedAndABoardCloses() {
        assertEquals("""{"type":"attn.ack","chatId":"c","seen":12}""", Control.attnAck("c", 12).toString())
        assertEquals("""{"type":"board.close","windowId":"w","boardTabId":"b"}""", Control.boardClose("w", "b").toString())
    }

    @Test fun renameIsOneLineOfAtMost200() {
        val t = Control.rename("c", "a\nb" + "x".repeat(300))
        assertEquals(200, t["title"].toString().trim('"').length)
    }

    @Test fun readsKnowTheirReplies() {
        assertEquals("history.page", Control.replyTo("history.list"))
        assertEquals("diff.hunks", Control.replyTo("diff.get"))
        assertEquals("raise.chal", Control.replyTo("raise.chal"))
    }

    @Test fun arsenalRaisesOnlyUpward() {
        assertEquals(true, Control.arsenalRaises("watch", "own"))
        assertEquals(false, Control.arsenalRaises("drive", "own"))
        assertEquals(true, Control.arsenalRaises(null, "watch"))
        assertEquals(true, Control.arsenalRaises("drive", "device"))
        assertEquals(false, Control.arsenalRaises("device", "drive"))
        assertEquals("Device", Control.arsenalName("device"))
    }
}
