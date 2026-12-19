package dev.kore.phone

import dev.kore.phone.ui.DeviceList
import dev.kore.phone.ui.DeviceList.Cue
import dev.kore.phone.ui.objs
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceListTest {
    private fun o(s: String): JsonObject = Json.parseToJsonElement(s).jsonObject
    private val now = 1_800_000_000_000L
    private val min = 60_000L
    private val none = object : DeviceList.Seen { override fun unread(chatId: String, at: Long?) = false }

    private val mac = o("""{
        "windows":[{"id":"w1","name":"kore","path":"~/Code/Projects/kore","tabs":[
            {"kind":"chat","chatId":"main"},{"kind":"chat","chatId":"two"},{"kind":"chat","chatId":"three"},
            {"kind":"chat","chatId":"design"},{"kind":"file","title":"a.swift"}]}],
        "chats":[
            {"id":"two","title":"Kore-2","provider":"claude","state":"idle","lastAt":${now - 14 * min},"last":"Landed 3 commits on main"},
            {"id":"main","title":"Kore-main","provider":"claude","state":"working","lastAt":${now - 30 * min},"last":"You: land it"},
            {"id":"three","title":"Kore-3","provider":"claude","state":"needsYou","lastAt":${now - 90 * min},"cards":[{"id":"c","kind":"permission","title":"Allow Bash: swift test\nmore"}]},
            {"id":"design","title":"Kore-notes","provider":"codex","state":"idle","lastAt":${now - 2 * min}}]}""")

    @Test fun aWindowListedTwiceIsOnePill() {
        val window = """{"id":"w_on","name":"OnFinance","path":"~/Code/OnFinance","tabs":[{"kind":"chat","chatId":"a"}]}"""
        val other = """{"id":"w_k","name":"kore","path":"~/Code/Projects/kore","tabs":[{"kind":"chat","chatId":"b"}]}"""
        val chats = """[{"id":"a","title":"A","provider":"claude","state":"idle","lastAt":$now},{"id":"b","title":"B","provider":"claude","state":"idle","lastAt":$now}]"""
        val snapshot = dev.kore.link.node.NodeClient.oneWindowEach(o("""{"windows":[$window,$other,$window],"chats":$chats}"""))
        val chips = DeviceList.chips(snapshot)
        assertEquals(listOf("w_on", "w_k"), chips.map { it.windowId })
        assertEquals(listOf(null, null), DeviceList.chipSuffixes(chips))
        assertEquals(listOf("A", "B"), DeviceList.rows(snapshot, null, now, none).map { it.title }.sorted())
        val merged = dev.kore.link.node.NodeClient.merge(snapshot, o("""{"windows":[$other,$window,$other]}"""))
        assertEquals(listOf("w_k", "w_on"), DeviceList.chips(merged).map { it.windowId })
    }

    @Test fun aBoxWindowAMacSentIsNotTheMacs() {
        val mine = """{"id":"w_of","name":"OnFinance","path":"~/Code/OnFinance","tabs":[{"kind":"chat","chatId":"a"}]}"""
        val empty = """{"id":"w_k","name":"kore","path":"~/Code/Projects/kore","tabs":[{"kind":"empty"}]}"""
        val box = """{"id":"w_box","name":"Onfinance","path":"/mybox/home/Onfinance","tabs":[{"kind":"chat","chatId":"b1"},{"kind":"board","board":{"sections":[{"chatIds":["b2"]}]}}]}"""
        val chats = """[{"id":"a","title":"A","provider":"claude","state":"idle","lastAt":$now},
            {"id":"b1","title":"B1","provider":"claude","state":"needsYou","device":"mybox","lastAt":$now},
            {"id":"b2","title":"B2","provider":"codex","state":"working","device":"mybox","lastAt":$now}]"""
        val sent = o("""{"windows":[$mine,$empty,$box],"chats":$chats}""")
        val own = DeviceList.own(sent)
        assertEquals(listOf("w_of", "w_k"), DeviceList.chips(own).map { it.windowId })
        assertEquals(1, DeviceList.chips(own).sumOf { it.chats })
        assertEquals(listOf("A"), DeviceList.rows(own, null, now, none).map { it.title })
        assertEquals(listOf("a"), own.objs("chats").map { it["id"].toString().trim('"') })
        val current = o("""{"windows":[$mine,$empty],"chats":[{"id":"a","title":"A","provider":"claude","state":"idle","lastAt":$now}]}""")
        assertTrue(DeviceList.own(current) === current)
        val boxPage = o("""{"windows":[{"id":"w_1","name":"Onfinance","path":"~/Onfinance","tabs":[{"kind":"chat","chatId":"x"}]}],
            "chats":[{"id":"x","title":"X","provider":"claude","state":"idle","lastAt":$now}]}""")
        assertTrue(DeviceList.own(boxPage) === boxPage)
    }

    @Test fun needsYouThenWorkingThenTheMostRecent() {
        val rows = DeviceList.rows(mac, null, now, none)
        assertEquals(listOf("Kore-3", "Kore-main", "Kore-notes", "Kore-2"), rows.map { it.title })
        assertEquals(listOf(Cue.NEEDS, Cue.WORKING, Cue.NONE, Cue.NONE), rows.map { it.cue })
    }

    @Test fun oneCuePerRowAndIdleSaysNothing() {
        val rows = DeviceList.rows(mac, null, now, none).associateBy { it.title }
        assertEquals("Asks to go ahead", rows.getValue("Kore-3").line)
        assertEquals("Working", rows.getValue("Kore-main").line)
        assertEquals("now", rows.getValue("Kore-main").age)
        assertEquals("Landed 3 commits on main", rows.getValue("Kore-2").line)
        assertEquals("14 m", rows.getValue("Kore-2").age)
        assertEquals("", rows.getValue("Kore-notes").line)
        assertTrue(rows.values.none { "idle" in it.line || "idle" in it.age })
    }

    @Test fun aChatWaitingOnACardSaysWhatItWaitsForInTheNotificationsWords() {
        val kinds = listOf("permission", "questions", "plan", "planReady", "signIn")
        val chats = kinds.mapIndexed { i, k -> """{"id":"$k","sessionId":"s$i","title":"$k","provider":"codex","state":"working","lastAt":$now,"cards":[{"id":"c","kind":"$k","title":"Card"}]}""" }
        val snap = o("""{"windows":[{"id":"w","name":"kore","tabs":[]}],"chats":[${chats.joinToString(",")},
            {"id":"left","sessionId":"s9","title":"Left","provider":"claude","state":"needsYou","lastAt":$now},
            {"id":"quiet","sessionId":"s8","title":"Quiet","provider":"claude","state":"idle","lastAt":$now}]}""")
        val rows = snap.objs("chats").associate { it["id"].toString().trim('"') to DeviceList.chatRow(it, "w", "", false, now, none)!! }
        val words = listOf("Asks to go ahead", "Has a question", "Has a plan to approve", "Plan ready to build", "Needs a sign-in on the Mac")
        assertEquals(words, kinds.map { rows.getValue(it).line })
        assertEquals(kinds.map { dev.kore.phone.background.Notifier.ask(if (it == "questions") "question" else it) }, words)
        assertTrue(kinds.all { rows.getValue(it).cue == Cue.NEEDS })
        assertEquals(Cue.NEEDS, rows.getValue("left").cue)
        assertEquals("Waiting for you", rows.getValue("left").line)
        assertEquals(Cue.NONE, rows.getValue("quiet").cue)
        val byKey = words.mapIndexed { i, w -> "s$i" to w }.toMap() + kinds.zip(words).toMap() + mapOf("s9" to "Waiting for you", "left" to "Waiting for you")
        assertEquals(byKey, DeviceList.needsByKey(snap))
        assertEquals(emptyMap<String, String>(), DeviceList.needsByKey(null))
    }

    private val box = o("""{
        "windows":[{"id":"t","name":"Test1","tabs":[]},{"id":"s","name":"soumil","tabs":[]},{"id":"o","name":"Onfinance","tabs":[]},{"id":"p","name":"Platform","tabs":[]}],
        "chats":[
            {"id":"c1","title":"Claude","windowId":"t","state":"idle","lastAt":${now - 120 * min},"last":"All 12 tests pass."},
            {"id":"m","title":"Main-struc","windowId":"o","state":"idle","lastAt":${now - 40 * min},"last":"Split the ledger module"},
            {"id":"sl","title":"Slack","windowId":"o","state":"idle","lastAt":${now - 180 * min},"last":"You: draft the release note"},
            {"id":"c2","title":"Claude","windowId":"p","state":"idle","lastAt":${now - 2 * 1440 * min},"last":"Deployed to staging."}]}""")

    @Test fun manyWindowsAreChipsAndRowsNameTheirWindow() {
        val chips = DeviceList.chips(box)
        assertEquals(listOf("Test1" to 1, "soumil" to 0, "Onfinance" to 2, "Platform" to 1), chips.map { it.name to it.chats })
        val all = DeviceList.rows(box, null, now, none)
        assertEquals(listOf("m", "c1", "sl", "c2"), all.map { it.chatId })
        assertEquals("Onfinance · Split the ledger module", all[0].line)
        assertEquals(listOf("40 m", "2 h", "3 h", "2 d"), all.map { it.age })
        val one = DeviceList.rows(box, "o", now, none)
        assertEquals(listOf("Split the ledger module", "You: draft the release note"), one.map { it.line })
        assertTrue(DeviceList.rows(box, "s", now, none).isEmpty())
    }

    @Test fun unreadIsThePhonesOwn() {
        val seen = object : DeviceList.Seen {
            override fun unread(chatId: String, at: Long?) = chatId == "two"
        }
        val rows = DeviceList.rows(mac, null, now, seen).associateBy { it.title }
        assertTrue(rows.getValue("Kore-2").unread)
        assertFalse(rows.getValue("Kore-notes").unread)
    }

    @Test fun ages() {
        assertEquals("now", DeviceList.age(now - 20_000, now))
        assertEquals("59 m", DeviceList.age(now - 59 * min, now))
        assertEquals("23 h", DeviceList.age(now - 23 * 60 * min, now))
        assertEquals("yesterday", DeviceList.age(now - 30 * 60 * min, now))
        assertEquals("3 d", DeviceList.age(now - 3 * 1440 * min, now))
        assertEquals("", DeviceList.age(null, now))
    }

    @Test fun equalRowsAreEqualSoTheListRebindsOnlyChanges() {
        val a = DeviceList.rows(mac, null, now, none)
        val b = DeviceList.rows(mac, null, now + 10_000, none)
        assertEquals(a, b)
    }

    @Test fun collidingChipNamesAddTheirFolder() {
        val chips = listOf(
            DeviceList.Chip("a", "kore", 1, "~/Code/Projects/kore"),
            DeviceList.Chip("b", "kore", 1, "~/Code/clones/kore"),
            DeviceList.Chip("c", "api", 1, "~/Work/x/api"),
            DeviceList.Chip("d", "api", 1, "~/Play/x/api"),
            DeviceList.Chip("e", "solo", 1, "~/solo"),
        )
        assertEquals(listOf("Projects", "clones", "Work/x", "Play/x", null), DeviceList.chipSuffixes(chips))
    }

    @Test fun arsenalTintsTheLogoSpinnerAndPrompt() {
        for (provider in listOf("claude", "codex")) {
            val own = if (provider == "codex") dev.kore.phone.ui.Tone.spinCodex else dev.kore.phone.ui.Tone.spinClaude
            for (tier in listOf(null, "off")) {
                val row = DeviceList.chatRow(o("""{"id":"a","provider":"$provider"${tier?.let { ",\"arsenal\":\"$it\"" } ?: ""}}"""), "w1", "", false, now, none)!!
                assertFalse(row.arsenal)
                assertEquals(null, dev.kore.phone.ui.logoTint(row.arsenalTier))
                assertEquals(own, dev.kore.phone.ui.workTint(provider, row.arsenalTier))
            }
            for (tier in listOf("watch", "own", "drive", "device", "full")) {
                val row = DeviceList.chatRow(o("""{"id":"a","provider":"$provider","arsenal":"$tier"}"""), "w1", "", false, now, none)!!
                assertTrue(row.arsenal)
                val blue = dev.kore.phone.ui.arsenalTint(tier)
                assertEquals(blue, dev.kore.phone.ui.logoTint(row.arsenalTier))
                assertEquals(blue, dev.kore.phone.ui.workTint(provider, row.arsenalTier))
            }
        }
    }

    @Test fun pinnedChatsComeFirstInTheirUsualOrder() {
        val pins = DeviceList.Pins { it == "c:two" || it == "c:design" }
        val rows = DeviceList.rows(mac, null, now, none, pins)
        assertEquals(listOf("Kore-notes", "Kore-2", "Kore-3", "Kore-main"), rows.map { it.title })
        assertEquals(listOf(true, true, false, false), rows.map { it.pinned })
    }

    @Test fun aWindowsListPinsToo() {
        val rows = DeviceList.rows(box, "o", now, none, DeviceList.Pins { it == "c:sl" })
        assertEquals(listOf("Slack", "Main-struc"), rows.map { it.title })
    }

    @Test fun noPinsKeepsTheOrder() {
        assertEquals(DeviceList.rows(mac, null, now, none).map { it.title }, DeviceList.rows(mac, null, now, none, DeviceList.Pins.NONE).map { it.title })
    }

    @Test fun aChatPinsByItsSessionThenItsId() {
        assertEquals(listOf("s:abc", "c:x", "s:x"), DeviceList.pinKeys(o("""{"id":"x","sessionId":"abc"}""")))
        assertEquals(listOf("c:x", "s:x"), DeviceList.pinKeys(o("""{"id":"x"}""")))
        assertEquals(listOf("c:x", "s:x"), DeviceList.pinKeys(o("""{"id":"x","sessionId":""}""")))
        assertEquals(listOf("s:abc", "c:abc"), DeviceList.historyPinKeys(o("""{"id":"abc"}""")))
    }

    @Test fun aBoxChatsPinAndItsNeedsYouAgreeBetweenHomeAndHistory() {
        val chat = o("""{"id":"H1","sessionId":"S1","title":"T","state":"idle","cards":[{"id":"c","kind":"permission","title":"Run"}]}""")
        val closedRow = o("""{"id":"H1","sessionId":"S1","title":"T"}""")
        val legacy = o("""{"id":"H2","title":"Old"}""")
        val book = HashSet<String>()
        fun pinned(keys: List<String>) = keys.any { it in book }
        fun pin(keys: List<String>) { book += keys.first() }
        pin(DeviceList.pinKeys(chat))
        assertTrue(pinned(DeviceList.historyPinKeys(closedRow)))
        book.clear()
        pin(DeviceList.historyPinKeys(closedRow))
        assertTrue(DeviceList.chatRow(chat, null, "", false, now, none, DeviceList.Pins { it in book })!!.pinned)
        book.clear()
        book += "s:H2"
        assertTrue(DeviceList.chatRow(o("""{"id":"H2","sessionId":"S2","title":"Old","state":"idle"}"""), null, "", false, now, none, DeviceList.Pins { it in book })!!.pinned)
        assertTrue(pinned(DeviceList.historyPinKeys(legacy)))
        val needs = DeviceList.needsByKey(o("""{"chats":[$chat]}"""))
        assertEquals("Asks to go ahead", DeviceList.historyKeys(closedRow).firstNotNullOfOrNull { needs[it] })
        assertEquals("Asks to go ahead", DeviceList.historyKeys(o("""{"id":"S1"}""")).firstNotNullOfOrNull { needs[it] })
    }

    @Test fun aPinByIdHoldsOnceTheSessionComes() {
        val pins = DeviceList.Pins { it == "c:x" }
        val later = DeviceList.chatRow(o("""{"id":"x","sessionId":"abc","title":"T","state":"idle"}"""), null, "", false, now, none, pins)
        assertTrue(later!!.pinned)
        assertEquals(listOf("s:abc", "c:x", "s:x"), later.pinKeys)
    }

    @Test fun theSessionIsReadAsTheLinkSendsIt() {
        val dir = checkNotNull(System.getProperty("kore.fixturesV1")) { "kore.fixturesV1 is set by the app's test task" }
        val delta = o(java.io.File(dir, "delta.session.json").readText())
        val chat = delta.objs("chats").single()
        assertEquals("s:0b4f6a2e-7c1d-4e8a-9f3b-5d2c1a0e9b77", DeviceList.pinKeys(chat).first())
        val row = DeviceList.chatRow(chat, null, "", false, now, none, DeviceList.Pins { it == "s:0b4f6a2e-7c1d-4e8a-9f3b-5d2c1a0e9b77" })
        assertTrue(row!!.pinned)
        assertFalse(DeviceList.chatRow(chat, null, "", false, now, none)!!.pinned)
    }

    @Test fun aReminderThatCameIsADotOnTheRow() {
        val came = DeviceList.chatRow(o("""{"id":"a","reminder":{"at":1,"firedAt":2}}"""), "w1", "", false, now, none)!!
        val waits = DeviceList.chatRow(o("""{"id":"b","reminder":{"at":9000000000000}}"""), "w1", "", false, now, none)!!
        val none2 = DeviceList.chatRow(o("""{"id":"c"}"""), "w1", "", false, now, none)!!
        assertTrue(came.reminded)
        assertFalse(waits.reminded || none2.reminded)
    }
}
