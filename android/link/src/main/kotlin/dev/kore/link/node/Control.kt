package dev.kore.link.node

import dev.kore.link.wire.ControlKind
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

object Control {
    sealed class Place {
        data class Board(val boardTabId: String, val sectionId: String? = null) : Place()
        data class Group(val groupId: String) : Place()
    }

    private fun cmd(type: String, body: JsonObjectBuilder.() -> Unit = {}) = buildJsonObject { put("type", type); body() }
    private fun cmd(kind: ControlKind, body: JsonObjectBuilder.() -> Unit = {}) = cmd(kind.wire, body)
    private fun JsonObjectBuilder.putOpt(key: String, value: String?) { if (value != null) put(key, value) }

    fun rename(chatId: String, title: String) = cmd(ControlKind.CHAT_RENAME) {
        put("chatId", chatId)
        put("title", title.lines().joinToString(" ").trim().take(200))
    }
    fun close(chatId: String, force: Boolean = false) = cmd(ControlKind.CHAT_CLOSE) { put("chatId", chatId); if (force) put("force", true) }
    fun select(chatId: String) = cmd(ControlKind.CHAT_SELECT) { put("chatId", chatId) }
    fun setModel(chatId: String, modelId: String) = cmd(ControlKind.CHAT_SET_MODEL) { put("chatId", chatId); put("modelId", modelId) }
    fun setEffort(chatId: String, level: String) = cmd(ControlKind.CHAT_SET_EFFORT) { put("chatId", chatId); put("level", level) }
    fun setFast(chatId: String, on: Boolean) = cmd(ControlKind.CHAT_SET_FAST) { put("chatId", chatId); put("on", on) }
    fun setPlan(chatId: String, on: Boolean) = cmd("chat.setPlan") { put("chatId", chatId); put("on", on) }
    fun compact(chatId: String, instructions: String? = null) = cmd(ControlKind.CHAT_COMPACT) {
        put("chatId", chatId)
        instructions?.trim()?.takeIf { it.isNotEmpty() }?.let { put("instructions", it) }
    }
    fun setAutoCompact(chatId: String, at: Int?) = cmd(ControlKind.CHAT_SET_AUTO_COMPACT) { put("chatId", chatId); put("at", at?.let(::JsonPrimitive) ?: JsonNull) }
    fun fork(chatId: String, entryId: String, after: Boolean) = cmd(ControlKind.CHAT_FORK) { put("chatId", chatId); put("entryId", entryId); put("after", after) }
    fun rollback(chatId: String, entryId: String, after: Boolean) = cmd(ControlKind.CHAT_ROLLBACK) { put("chatId", chatId); put("entryId", entryId); put("after", after) }
    fun retry(chatId: String, turnId: String? = null) = cmd(ControlKind.CHAT_RETRY) { put("chatId", chatId); putOpt("turnId", turnId) }
    fun continueTurn(chatId: String) = cmd(ControlKind.CHAT_CONTINUE) { put("chatId", chatId) }
    fun sendAtReset(chatId: String, text: String, blobs: List<String> = emptyList()) = cmd(ControlKind.CHAT_SEND_AT_RESET) {
        put("chatId", chatId)
        put("text", text)
        if (blobs.isNotEmpty()) put("blobs", JsonArray(blobs.map(::JsonPrimitive)))
    }
    fun cancelContinue(chatId: String) = cmd(ControlKind.CHAT_CANCEL_CONTINUE) { put("chatId", chatId) }
    fun setDraft(chatId: String, text: String) = cmd(ControlKind.CHAT_SET_DRAFT) { put("chatId", chatId); put("text", text) }
    data class DraftFile(val sha256: String, val name: String, val mime: String, val size: Long, val blob: String? = null)
    fun setDraftFiles(chatId: String, files: List<DraftFile>) = cmd(ControlKind.CHAT_SET_DRAFT) {
        put("chatId", chatId)
        put("files", JsonArray(files.map { f ->
            buildJsonObject {
                put("sha256", f.sha256); put("name", f.name); put("mime", f.mime); put("size", f.size)
                if (f.blob != null) put("blob", f.blob)
            }
        }))
    }

    fun send(chatId: String, text: String, blobs: List<String> = emptyList()) = cmd("chat.send") {
        put("chatId", chatId)
        put("text", text)
        if (blobs.isNotEmpty()) put("blobs", JsonArray(blobs.map(::JsonPrimitive)))
    }
    fun stop(chatId: String) = cmd("chat.stop") { put("chatId", chatId) }
    fun setMode(chatId: String, modeId: String) = cmd("chat.setMode") { put("chatId", chatId); put("modeId", modeId) }
    fun answer(chatId: String, cardId: String, action: String, digest: String, answers: Map<String, List<String>>? = null) = cmd("chat.answer") {
        put("chatId", chatId); put("cardId", cardId); put("action", action); put("digest", digest)
        answers?.let { a -> put("answers", buildJsonObject { a.forEach { (q, labels) -> put(q, JsonArray(labels.map(::JsonPrimitive))) } }) }
    }

    fun newChatInFolder(folder: String, provider: String) = cmd(ControlKind.CHAT_NEW) { put("folder", folder); put("provider", provider) }
    fun foldersList() = cmd(ControlKind.FOLDERS_LIST)
    fun fsList(path: String?) = cmd(ControlKind.FS_LIST) { putOpt("path", path) }
    fun fsMkdir(path: String) = cmd(ControlKind.FS_MKDIR) { put("path", path) }
    fun folderAdd(path: String) = cmd(ControlKind.FOLDER_ADD) { put("path", path) }

    fun newChat(windowId: String, provider: String, modelId: String? = null, place: Place? = null) = cmd(ControlKind.CHAT_NEW) {
        put("windowId", windowId)
        put("provider", provider)
        putOpt("modelId", modelId)
        when (place) {
            is Place.Board -> put("place", buildJsonObject { put("boardTabId", place.boardTabId); putOpt("sectionId", place.sectionId) })
            is Place.Group -> put("place", buildJsonObject { put("groupId", place.groupId) })
            null -> Unit
        }
    }

    val ARSENAL_TIERS = listOf("off", "watch", "own", "drive", "device")
    fun arsenalName(tier: String?): String = when (tier ?: "off") {
        "off" -> "Off"
        "watch" -> "Read"
        "own" -> "Window"
        "drive" -> "Workspace"
        "device" -> "Device"
        else -> tier!!
    }
    fun arsenalRaises(from: String?, to: String): Boolean = ARSENAL_TIERS.indexOf(to) > maxOf(ARSENAL_TIERS.indexOf(from ?: "off"), 0)
    fun setArsenal(chatId: String, tier: String) = cmd(ControlKind.CHAT_SET_ARSENAL) { put("chatId", chatId); put("tier", tier) }
    fun arsenalStopAll() = cmd(ControlKind.ARSENAL_STOP_ALL)

    fun tabMove(windowId: String, tabId: String, index: Int) = cmd(ControlKind.TAB_MOVE) { put("windowId", windowId); put("tabId", tabId); put("index", index) }
    fun tabReopen(windowId: String) = cmd(ControlKind.TAB_REOPEN) { put("windowId", windowId) }
    fun reminder(chatId: String, at: Long?, note: String? = null, zone: String? = null) = cmd(ControlKind.CHAT_REMINDER) {
        put("chatId", chatId)
        if (at != null) put("reminder", buildJsonObject { put("at", at); putOpt("note", note); putOpt("zone", zone) })
    }
    fun attnAck(chatId: String, seen: Int) = cmd(ControlKind.ATTN_ACK) { put("chatId", chatId); put("seen", seen) }
    fun groupSet(windowId: String, tabId: String, groupId: String?) = cmd(ControlKind.GROUP_SET) {
        put("windowId", windowId); put("tabId", tabId); put("groupId", groupId?.let(::JsonPrimitive) ?: JsonNull)
    }
    fun groupEdit(windowId: String, groupId: String, name: String? = null, color: String? = null, folded: Boolean? = null) = cmd(ControlKind.GROUP_EDIT) {
        put("windowId", windowId); put("groupId", groupId)
        putOpt("name", name?.trim()); putOpt("color", color); folded?.let { put("folded", it) }
    }
    fun groupUngroup(windowId: String, groupId: String) = cmd(ControlKind.GROUP_UNGROUP) { put("windowId", windowId); put("groupId", groupId) }
    fun groupClose(windowId: String, groupId: String, force: Boolean = false) = cmd(ControlKind.GROUP_CLOSE) {
        put("windowId", windowId); put("groupId", groupId); if (force) put("force", true)
    }
    fun boardNew(windowId: String) = cmd(ControlKind.BOARD_NEW) { put("windowId", windowId) }
    fun boardClose(windowId: String, boardTabId: String) = cmd(ControlKind.BOARD_CLOSE) { put("windowId", windowId); put("boardTabId", boardTabId) }
    fun boardAttach(windowId: String, chatId: String, boardTabId: String, sectionId: String? = null) = cmd(ControlKind.BOARD_ATTACH) {
        put("windowId", windowId); put("chatId", chatId); put("boardTabId", boardTabId); putOpt("sectionId", sectionId)
    }
    fun boardDetach(windowId: String, boardTabId: String, chatId: String, toTab: Boolean = false) = cmd(ControlKind.BOARD_DETACH) {
        put("windowId", windowId); put("boardTabId", boardTabId); put("chatId", chatId); put("toTab", toTab)
    }
    sealed class SectionChange {
        data class Name(val name: String) : SectionChange()
        data class Swatch(val swatch: String?) : SectionChange()
        data class MergeInto(val sectionId: String) : SectionChange()
        data object Remove : SectionChange()
    }
    fun boardSection(windowId: String, boardTabId: String, sectionId: String, change: SectionChange) = cmd(ControlKind.BOARD_SECTION) {
        put("windowId", windowId); put("boardTabId", boardTabId); put("sectionId", sectionId)
        when (change) {
            is SectionChange.Name -> put("name", change.name.trim())
            is SectionChange.Swatch -> put("swatch", change.swatch?.let(::JsonPrimitive) ?: JsonNull)
            is SectionChange.MergeInto -> put("mergeInto", change.sectionId)
            SectionChange.Remove -> put("remove", true)
        }
    }
    fun windowOpen(recentId: String) = cmd(ControlKind.WINDOW_OPEN) { put("recentId", recentId) }
    fun windowShow(windowId: String) = cmd(ControlKind.WINDOW_OPEN) { put("windowId", windowId) }
    fun windowReopen() = cmd(ControlKind.WINDOW_REOPEN)
    fun windowClose(windowId: String, force: Boolean = false) = cmd(ControlKind.WINDOW_CLOSE) { put("windowId", windowId); if (force) put("force", true) }
    fun historyOpen(windowId: String, sessionId: String) = cmd(ControlKind.HISTORY_OPEN) { put("windowId", windowId); put("sessionId", sessionId) }
    fun historyRename(windowId: String, sessionId: String, title: String) = cmd(ControlKind.HISTORY_RENAME) {
        put("windowId", windowId); put("sessionId", sessionId); put("title", title.lines().joinToString(" ").trim().take(200))
    }
    fun historyArchive(windowId: String, sessionId: String, on: Boolean) = cmd(ControlKind.HISTORY_ARCHIVE) {
        put("windowId", windowId); put("sessionId", sessionId); put("on", on)
    }

    data class CopyEnd(val device: String?, val windowId: String, val chatId: String? = null, val sessionId: String? = null)

    fun copyVia(id: String, from: CopyEnd, to: CopyEnd, provider: String, title: String, again: Boolean = false) = cmd(ControlKind.CHAT_COPY_VIA) {
        fun end(e: CopyEnd) = buildJsonObject { putOpt("device", e.device); put("windowId", e.windowId); putOpt("chatId", e.chatId); putOpt("sessionId", e.sessionId) }
        put("copy", buildJsonObject {
            put("id", id)
            if (again) put("again", true)
            put("from", end(from))
            put("to", end(CopyEnd(to.device, to.windowId)))
            put("provider", provider)
            put("title", title.lines().joinToString(" ").trim().take(200))
        })
    }

    fun historyList(windowId: String, query: String = "", archived: Boolean = false, offset: Int = 0): JsonObject = buildJsonObject {
        put("t", "history.list"); put("windowId", windowId); put("query", query); put("archived", archived); put("offset", offset)
    }
    fun diffGet(chatId: String, turnId: String, path: String): JsonObject = buildJsonObject {
        put("t", "diff.get"); put("chatId", chatId); put("turnId", turnId); put("path", path)
    }
    fun txEarlier(chatId: String): JsonObject = buildJsonObject { put("t", "tx.earlier"); put("chatId", chatId) }
    fun txMore(chatId: String, count: Int = 60): JsonObject = buildJsonObject { put("t", "tx.more"); put("chatId", chatId); put("count", count) }

    fun raiseChallenge(chatId: String, modeId: String): JsonObject = buildJsonObject {
        put("t", "raise.chal"); put("chatId", chatId); put("modeId", modeId)
    }

    fun raise(chatId: String, modeId: String, nonce: String, sig: String) = cmd("raise") {
        put("chatId", chatId); put("modeId", modeId); put("nonce", nonce); put("sig", sig)
    }

    fun raiseKey(id: String, pub: String): JsonObject = buildJsonObject { put("t", "raise.key"); put("id", id); put("pub", pub) }

    fun leave(id: String): JsonObject = buildJsonObject { put("t", "leave"); put("id", id) }

    fun txOpen(chatId: String, last: Int = 60): JsonObject = buildJsonObject { put("t", "tx.open"); put("chatId", chatId); put("last", last) }
    fun txClose(chatId: String): JsonObject = buildJsonObject { put("t", "tx.close"); put("chatId", chatId) }
    fun presence(onScreen: Boolean, chatId: String?): JsonObject = buildJsonObject {
        put("t", "presence"); put("onScreen", onScreen); putOpt("chatId", chatId)
    }
    fun blobGet(id: String, chatId: String, ref: String, variant: String, offset: Int = 0): JsonObject = buildJsonObject {
        put("t", "blob.get"); put("id", id); put("chatId", chatId); put("ref", ref); put("variant", variant); put("offset", offset)
    }
    fun appGet(id: String, part: String, offset: Long = 0): JsonObject = buildJsonObject {
        put("t", "app.get"); put("id", id); put("part", part); put("offset", offset)
    }
    fun rekeyResult(id: String, ok: Boolean, message: String? = null): JsonObject = buildJsonObject {
        put("t", dev.kore.link.trust.Rekey.RESULT); put("id", id); put("ok", ok); put("rev", 0)
        if (message != null) put("message", message)
    }
    fun logsChunk(id: String, offset: Int, total: Int, text: String): JsonObject = buildJsonObject {
        put("t", "logs.chunk"); put("id", id); put("offset", offset); put("total", total); put("text", text)
    }
    fun accountUsage(provider: String) = cmd(ControlKind.ACCOUNT_USAGE) { put("provider", provider) }

    fun envelope(id: String, cmd: JsonObject): JsonObject = buildJsonObject { put("t", "cmd"); put("id", id); put("cmd", cmd) }

    const val NEW_GROUP = "new"
    const val NEW_SECTION = "new"

    fun replyTo(request: String): String? = when (request) {
        "history.list" -> "history.page"
        "diff.get" -> "diff.hunks"
        "import.list" -> "import.page"
        "at.search" -> "at.results"
        "raise.chal" -> "raise.chal"
        else -> null
    }
}
