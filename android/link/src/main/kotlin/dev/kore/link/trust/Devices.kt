package dev.kore.link.trust

import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

enum class NodeKind(val wire: String) {
    MAC("mac"), BOX("box"), PHONE("phone");

    companion object {
        fun of(s: String?): NodeKind? = entries.firstOrNull { it.wire == s }
    }
}

data class Device(
    val id: UUID,
    val name: String,
    val kind: NodeKind,
    val identityKey: ByteArray,
    val nodeKeys: List<String>,
    val fqdn: String,
    val abilities: List<String> = emptyList(),
    val owner: Boolean = false,
    val userId: Long? = null,
    val tags: List<String> = emptyList(),
    val raiseKey: ByteArray? = null,
    val paused: Boolean = false,
    val via: Set<UUID> = emptySet(),
    val enclaveKey: Boolean? = null,
    val keyChangedAt: Long? = null,
) {
    val shortName: String get() = fqdn.substringBefore('.').ifEmpty { name }

    fun withNodeKey(key: String): Device =
        if (key in nodeKeys) this else copy(nodeKeys = (nodeKeys + key).takeLast(MAX_NODE_KEYS))

    fun toJson(local: Boolean = false): JsonObject = buildJsonObject {
        put("id", id.toString().uppercase())
        put("name", name)
        put("kind", kind.wire)
        put("abilities", JsonArray(abilities.map(::JsonPrimitive)))
        if (owner) put("owner", true)
        put("identityKey", b64(identityKey))
        put("nodeKeys", JsonArray(nodeKeys.map(::JsonPrimitive)))
        userId?.let { put("userId", it) }
        if (tags.isNotEmpty()) put("tags", JsonArray(tags.map(::JsonPrimitive)))
        put("fqdn", fqdn)
        raiseKey?.let { put("raiseKey", b64(it)) }
        if (paused) put("paused", true)
        enclaveKey?.let { put("enclaveKey", it) }
        if (local && via.isNotEmpty()) put("via", JsonArray(via.map { JsonPrimitive(it.toString()) }))
        if (local) keyChangedAt?.let { put("keyChangedAt", it) }
    }

    override fun equals(other: Any?): Boolean = other is Device && toJson() == other.toJson()
    override fun hashCode(): Int = toJson().hashCode()

    companion object {
        const val MAX_NODE_KEYS = 3

        fun fromJson(o: JsonObject): Device? = runCatching {
            Device(
                id = UUID.fromString(o.s("id")!!),
                name = o.s("name")!!,
                kind = NodeKind.of(o.s("kind"))!!,
                identityKey = Base64.getDecoder().decode(o.s("identityKey")!!),
                nodeKeys = (o["nodeKeys"] as JsonArray).map { (it as JsonPrimitive).content },
                fqdn = o.s("fqdn") ?: "",
                abilities = (o["abilities"] as? JsonArray)?.map { (it as JsonPrimitive).content }.orEmpty(),
                owner = (o["owner"] as? JsonPrimitive)?.booleanOrNull ?: false,
                userId = (o["userId"] as? JsonPrimitive)?.longOrNull,
                tags = (o["tags"] as? JsonArray)?.map { (it as JsonPrimitive).content }.orEmpty(),
                raiseKey = o.s("raiseKey")?.let { Base64.getDecoder().decode(it) },
                paused = (o["paused"] as? JsonPrimitive)?.booleanOrNull ?: false,
                via = (o["via"] as? JsonArray)?.mapNotNull { runCatching { UUID.fromString((it as JsonPrimitive).content) }.getOrNull() }.orEmpty().toSet(),
                enclaveKey = (o["enclaveKey"] as? JsonPrimitive)?.booleanOrNull,
                keyChangedAt = (o["keyChangedAt"] as? JsonPrimitive)?.longOrNull,
            ).takeIf { it.identityKey.isNotEmpty() && it.nodeKeys.size <= MAX_NODE_KEYS }
        }.getOrNull()

        private fun JsonObject.s(k: String) = (this[k] as? JsonPrimitive)?.contentOrNull
        internal fun b64(b: ByteArray): String = Base64.getEncoder().encodeToString(b)
    }
}

class DeviceBook(initial: List<Device> = emptyList(), private val save: (List<Device>) -> Unit = {}) {
    private val devices = LinkedHashMap<UUID, Device>().apply { initial.forEach { put(it.id, it) } }

    @Synchronized fun all(): List<Device> = devices.values.toList()
    @Synchronized fun get(id: UUID): Device? = devices[id]

    @Synchronized fun put(device: Device) {
        devices[device.id] = devices[device.id]?.let { device.copy(via = device.via + it.via) } ?: device
        save(devices.values.toList())
    }

    @Synchronized fun remove(id: UUID) {
        if (devices.remove(id) != null) save(devices.values.toList())
    }

    @Synchronized fun clear() {
        devices.clear()
        save(emptyList())
    }

    @Synchronized fun applyDirectory(from: UUID, self: UUID, records: List<Device>) {
        val mac = devices[from] ?: return
        if (mac.kind != NodeKind.MAC) return
        val listed = HashSet<UUID>()
        for (r in records) {
            if (r.id == self || r.kind == NodeKind.PHONE) continue
            listed += r.id
            val known = devices[r.id]
            devices[r.id] = if (known != null && known.kind == NodeKind.MAC) known.copy(name = r.name)
            else if (known != null) r.copy(nodeKeys = (known.nodeKeys + r.nodeKeys).distinct().takeLast(Device.MAX_NODE_KEYS), via = known.via + from)
            else r.copy(via = setOf(from))
        }
        for (d in devices.values.toList()) {
            if (d.kind != NodeKind.BOX || d.id in listed || (d.via.isNotEmpty() && from !in d.via)) continue
            val others = d.via - from
            if (others.isEmpty()) devices.remove(d.id) else devices[d.id] = d.copy(via = others)
        }
        save(devices.values.toList())
    }
}
