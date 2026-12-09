package dev.kore.phone.ui

import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class PendingFiles(private val dir: File, private val scope: CoroutineScope) {
    data class Item(
        val id: String, val name: String, val mime: String, val blobId: String? = null,
        val sha: String? = null, val size: Long = 0, val remote: Boolean = false,
    )

    sealed interface Outcome {
        data class Uploaded(val blobId: String) : Outcome
        data class Refused(val why: String) : Outcome
        data object NoAnswer : Outcome
    }

    private val index = File(dir, INDEX)
    private val shotFile = File(dir, SHOT)
    private val itemsFlow = MutableStateFlow(load())
    val items: StateFlow<List<Item>> = itemsFlow.asStateFlow()
    private val refusedFlow = MutableSharedFlow<Pair<String, String>>(extraBufferCapacity = 16)
    val refused: SharedFlow<Pair<String, String>> = refusedFlow.asSharedFlow()

    fun file(id: String): File = File(dir, id)

    @Synchronized fun add(name: String, mime: String, bytes: ByteArray): Item {
        dir.mkdirs()
        val picture = mime.startsWith("image/") && bytes.isNotEmpty() && bytes.size <= DraftPictures.SIZE_MAX
        val item = Item(UUID.randomUUID().toString(), name, mime, sha = if (picture) DraftPictures.sha256(bytes) else null, size = bytes.size.toLong())
        file(item.id).writeBytes(bytes)
        set(itemsFlow.value + item)
        return item
    }

    @Synchronized fun restore(back: List<Item>) {
        val have = itemsFlow.value.map { it.id }.toSet()
        set(back.filter { it.id !in have && file(it.id).exists() } + itemsFlow.value)
    }

    @Synchronized fun addRemote(sha: String, name: String, mime: String, size: Long, thumb: ByteArray?): Item? {
        if (itemsFlow.value.any { it.sha == sha }) return null
        dir.mkdirs()
        val item = Item(UUID.randomUUID().toString(), name, mime, DraftPictures.REF + sha, sha, size, remote = true)
        file(item.id).writeBytes(thumb ?: ByteArray(0))
        set(itemsFlow.value + item)
        return item
    }

    @Synchronized fun removeShas(shas: Set<String>) {
        val (gone, keep) = itemsFlow.value.partition { it.sha != null && it.sha in shas }
        if (gone.isEmpty()) return
        set(keep)
        gone.forEach { file(it.id).delete() }
    }

    @Synchronized fun uploaded(id: String, blobId: String?) {
        if (itemsFlow.value.none { it.id == id }) return
        set(itemsFlow.value.map { if (it.id == id) it.copy(blobId = blobId) else it })
    }

    @Synchronized fun remove(id: String) {
        set(itemsFlow.value.filterNot { it.id == id })
        file(id).delete()
    }

    @Synchronized fun take(ids: Collection<String>): List<Item> {
        val (out, keep) = itemsFlow.value.partition { it.id in ids }
        set(keep)
        return out
    }

    @Synchronized fun forget(ids: Collection<String>) {
        val shown = itemsFlow.value.map { it.id }.toSet()
        ids.filter { it !in shown }.forEach { file(it).delete() }
    }

    var shot: File?
        @Synchronized get() = runCatching { shotFile.readText().trim() }.getOrNull()?.takeIf { it.isNotEmpty() }?.let(::File)
        @Synchronized set(value) {
            if (value == null) shotFile.delete() else { dir.mkdirs(); write(shotFile, value.path) }
        }

    private var draining: Job? = null

    @Synchronized fun drain(up: Flow<Boolean>, upload: suspend (Item, ByteArray) -> Outcome) {
        if (draining?.isActive == true) return
        draining = scope.launch {
            var wait = RETRY_MS
            while (true) {
                val next = synchronized(this@PendingFiles) { itemsFlow.value.firstOrNull { it.blobId == null } } ?: break
                up.first { it }
                if (itemsFlow.value.none { it.id == next.id }) continue
                val bytes = runCatching { file(next.id).readBytes() }.getOrNull()
                if (bytes == null) {
                    remove(next.id)
                    refusedFlow.tryEmit(next.name to UNREAD)
                    continue
                }
                when (val o = upload(next, bytes)) {
                    is Outcome.Uploaded -> { wait = RETRY_MS; uploaded(next.id, o.blobId) }
                    is Outcome.Refused -> { remove(next.id); refusedFlow.tryEmit(next.name to o.why) }
                    Outcome.NoAnswer -> { delay(wait); wait = minOf(wait * 2, RETRY_CAP_MS) }
                }
            }
        }
    }

    private fun set(list: List<Item>) {
        itemsFlow.value = list
        dir.mkdirs()
        write(index, JsonArray(list.map { i ->
            JsonObject(mapOf("id" to JsonPrimitive(i.id), "name" to JsonPrimitive(i.name), "mime" to JsonPrimitive(i.mime),
                "blobId" to (i.blobId?.let(::JsonPrimitive) ?: JsonNull), "sha" to (i.sha?.let(::JsonPrimitive) ?: JsonNull),
                "size" to JsonPrimitive(i.size), "remote" to JsonPrimitive(i.remote)))
        }).toString())
    }

    private fun load(): List<Item> {
        val list = runCatching {
            Json.parseToJsonElement(index.readText()) as JsonArray
        }.getOrNull()?.mapNotNull { e ->
            runCatching {
                val o = e.jsonObject
                Item(o["id"]!!.jsonPrimitive.content, o["name"]!!.jsonPrimitive.content, o["mime"]!!.jsonPrimitive.content,
                    o["blobId"]?.jsonPrimitive?.contentOrNull, o["sha"]?.jsonPrimitive?.contentOrNull,
                    o["size"]?.jsonPrimitive?.contentOrNull?.toLongOrNull() ?: 0, o["remote"]?.jsonPrimitive?.contentOrNull == "true")
            }.getOrNull()
        }?.filter { file(it.id).exists() } ?: emptyList()
        val keep = list.map { it.id }.toSet() + INDEX + SHOT
        dir.listFiles()?.forEach { if (it.name !in keep) it.delete() }
        return list
    }

    private fun write(f: File, text: String) {
        val tmp = File(f.path + ".tmp")
        tmp.writeText(text)
        if (!tmp.renameTo(f)) { f.writeText(text); tmp.delete() }
    }

    companion object {
        const val RETRY_MS = 2_000L
        const val RETRY_CAP_MS = 30_000L
        const val UNREAD = "couldn't be read"
        private const val INDEX = "index.json"
        private const val SHOT = "shot"
        private val all = HashMap<String, PendingFiles>()

        @Synchronized fun of(cacheDir: File, chatId: String, scope: CoroutineScope): PendingFiles =
            all.getOrPut(chatId) { PendingFiles(File(File(cacheDir, "attach"), folder(chatId)), scope) }

        fun folder(chatId: String): String = chatId.replace(Regex("[^A-Za-z0-9._-]"), "_").ifEmpty { "_" }

        @Synchronized internal fun forgetAll() = all.clear()
    }
}
