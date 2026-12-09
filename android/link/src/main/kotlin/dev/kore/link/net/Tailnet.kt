package dev.kore.link.net

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

data class TailnetNode(
    val dnsName: String,
    val hostName: String,
    val os: String,
    val online: Boolean,
    val userId: Long?,
    val login: String?,
    val nodeKey: String,
    val ips: List<String>,
    val tags: List<String> = emptyList(),
) {
    val address: String get() = ips.firstOrNull { '.' in it } ?: ips.firstOrNull() ?: dnsName.trimEnd('.')
    val shortName: String get() = dnsName.substringBefore('.').ifEmpty { hostName }

    companion object {
        private val json = Json { ignoreUnknownKeys = true }

        fun fromJson(o: JsonObject): TailnetNode? = runCatching {
            fun s(k: String) = (o[k] as? JsonPrimitive)?.contentOrNull
            TailnetNode(
                dnsName = s("dnsName") ?: "",
                hostName = s("hostName") ?: "",
                os = s("os") ?: "",
                online = (o["online"] as? JsonPrimitive)?.booleanOrNull ?: false,
                userId = (o["userId"] as? JsonPrimitive)?.longOrNull?.takeIf { it != 0L },
                login = s("login"),
                nodeKey = s("nodeKey")!!.also { require(it.isNotEmpty()) },
                ips = (o["ips"] as? JsonArray)?.map { (it as JsonPrimitive).content }.orEmpty(),
                tags = (o["tags"] as? JsonArray)?.map { (it as JsonPrimitive).content }.orEmpty(),
            )
        }.getOrNull()

        fun parse(text: String): TailnetNode? = runCatching { fromJson(json.parseToJsonElement(text) as JsonObject) }.getOrNull()
        fun parseList(text: String): List<TailnetNode> =
            runCatching { (json.parseToJsonElement(text) as JsonArray).mapNotNull { fromJson(it as JsonObject) } }.getOrDefault(emptyList())
    }
}

interface Tailnet {
    fun state(): String
    fun authUrl(): String?
    fun self(): TailnetNode?
    fun peers(): List<TailnetNode>
    fun whois(ip: String): TailnetNode?
    fun dial(address: String, port: Int, timeoutMs: Long): ByteConn
    fun start()
    fun stop()
    fun online(): Boolean = true
    fun logout()

    fun onlinePeers(): String = ""

    fun waitPeers(known: String, timeoutMs: Long): String? = null

    companion object {
        const val RUNNING = "Running"
        const val NEEDS_LOGIN = "NeedsLogin"
        const val NEEDS_MACHINE_AUTH = "NeedsMachineAuth"
        const val PORT = 47470
    }
}
