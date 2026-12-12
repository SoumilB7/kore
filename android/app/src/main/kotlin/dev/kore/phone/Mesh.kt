package dev.kore.phone

import android.os.Build
import dev.kore.link.net.LinkSession
import dev.kore.link.net.NetDialer
import dev.kore.link.net.PhoneIdentity
import dev.kore.link.net.Tailnet
import dev.kore.link.node.JoinFlow
import dev.kore.link.node.NodeClient
import dev.kore.link.node.NodeMachine
import dev.kore.link.node.SingleFlight
import dev.kore.link.node.TailnetKeeper
import dev.kore.link.node.TailnetSwitch
import dev.kore.link.trust.Device
import dev.kore.link.trust.DeviceBook
import dev.kore.link.trust.NodeKind
import dev.kore.phone.background.Notifier
import dev.kore.phone.background.SignInService
import dev.kore.phone.link.IdentityKey
import dev.kore.phone.link.RaiseKey
import dev.kore.tailnet.EmbeddedTailnet
import java.io.File
import java.util.UUID
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject

class Mesh(private val app: KoreApp) {
    private val prefs = app.getSharedPreferences("kore", android.content.Context.MODE_PRIVATE)

    private val standIn = StandIns.current
    val tailnet: Tailnet by lazy {
        standIn?.tailnet ?: EmbeddedTailnet(app, hostname()).also { it.onNetworkChanged = { nodes.value.forEach(NodeClient::reconnectNow) } }
    }
    val raiseKey = RaiseKey({ app.frontActivity }, ::renewRaiseKey)
    private val raiseSigner = SingleFlight(raiseKey)

    val deviceId: UUID
        get() = prefs.getString("device", null)?.let(UUID::fromString) ?: UUID.randomUUID().also { prefs.edit().putString("device", it.toString()).apply() }

    val name: String by lazy { PhoneName.of(app) }

    private fun identity() =
        PhoneIdentity(deviceId, IdentityKey, name, Build.MODEL ?: "Android", runCatching { raiseKey.publicKey }.getOrNull())

    private val bookFile = File(app.noBackupFilesDir, "devices.json")
    val book = DeviceBook(standIn?.devices ?: load()) { if (standIn == null) save(it) }
    val dialer by lazy { NetDialer(tailnet, ::identity, app.scope) }
    private val switch by lazy { TailnetSwitch(tailnet) }
    val join by lazy {
        JoinFlow(tailnet, dialer::enroll, app.scope, ::joined, start = {
            leaving?.join()
            if (!networkOn) prefs.edit().putBoolean("network", true).apply()
            keeper.up()
        }, restart = { switch.set(false); switch.set(true) })
    }
    private val keeper: TailnetKeeper by lazy {
        TailnetKeeper(tailnet, switch, join, app.scope, { TailnetKeeper.Settings(networkOn, inBook) },
            onUp = { signedIn ->
                app.log.info("tailnet", "state" to if (signedIn) "up" else "signed-out")
                troubled = false
                nodesFlow.value.forEach { it.start(); it.post(if (signedIn) NodeMachine.Event.SignedIn else NodeMachine.Event.SignedOut) }
                if (peerFollow == null) peerFollow = peerWatch.follow(nodes)
            },
            onDown = {
                app.log.info("tailnet", "state" to "down")
                peerFollow?.cancel()
                peerFollow = null
                peerWatch.stop()
                nodesFlow.value.forEach(NodeClient::stop)
            },
            onTrouble = { e ->
                android.util.Log.w("kore", "tailnet: start failed (${e::class.simpleName}), trying again")
                app.log.warn("tailnet", "state" to "start-failed", "class" to e.javaClass.name)
                if (!troubled && joined) say("Tailscale didn't start · trying again")
                troubled = true
            },
            realtime = android.os.SystemClock::elapsedRealtime,
            keep = { nodesFlow.value.any(NodeClient::followsWork) })
    }
    @Volatile private var troubled = false
    private val peerWatch by lazy { dev.kore.link.node.PeerWatch(tailnet, app.scope, { nodesFlow.value }) }
    @Volatile private var peerFollow: kotlinx.coroutines.Job? = null

    val services = dev.kore.phone.ui.ServiceCards(app.scope, { app.frontActivity }, { deviceId })

    private val nodesFlow = MutableStateFlow<List<NodeClient>>(emptyList())
    val nodes: StateFlow<List<NodeClient>> = nodesFlow.asStateFlow()
    private val notifiers = HashMap<UUID, Pair<Notifier, Job>>()
    private val attnOnce = dev.kore.phone.background.AttnOnce()

    val joined: Boolean get() = leaving?.isActive != true && inBook

    private val inBook: Boolean get() = book.all().any { it.kind == NodeKind.MAC }

    @Volatile private var leaving: Job? = null

    var networkOn: Boolean
        get() = prefs.getBoolean("network", true)
        set(on) {
            prefs.edit().putBoolean("network", on).apply()
            apply()
        }

    private var onScreen = false

    init {
        syncNodes()
        keeper.running
        app.scope.launch {
            join.step.collect {
                app.log.info("join", "step" to JoinFlow.label(it))
                if (!JoinFlow.signingIn(it)) SignInService.stop(app)
            }
        }
    }

    fun node(id: UUID?): NodeClient? = nodesFlow.value.firstOrNull { it.id == id } ?: if (id == null) nodesFlow.value.firstOrNull() else null
    fun node(id: String?): NodeClient? = node(id?.let { runCatching { UUID.fromString(it) }.getOrNull() })
    fun ownerName(): String = nodesFlow.value.firstOrNull { it.device.value.kind == NodeKind.MAC }?.name ?: "your Mac"

    fun caps(n: NodeClient?): Set<String> =
        if (n == null) emptySet() else dev.kore.phone.ui.Offers.caps(n.welcome.value, prefs.getStringSet(capsKey(n.id), null))

    private fun capsKey(id: UUID) = "caps.$id"

    val macName: String get() = ownerName()

    fun keyChangedAt(id: UUID): Long? = book.get(id)?.keyChangedAt

    fun macFor(n: NodeClient): String {
        val d = n.device.value
        if (d.kind == NodeKind.MAC) return n.name
        return d.via.firstNotNullOfOrNull { id -> nodesFlow.value.firstOrNull { it.id == id }?.name } ?: ownerName()
    }
    val many: Boolean get() = nodesFlow.value.size > 1

    fun onScreen(on: Boolean) {
        onScreen = on
        keeper.onScreen(on)
        if (on) apply()
        if (on && keeper.running) app.scope.launch {
            if (runCatching { tailnet.state() }.getOrNull() == Tailnet.NEEDS_LOGIN) nodesFlow.value.forEach { it.post(NodeMachine.Event.SignedOut) }
        }
        nodesFlow.value.forEach {
            if (on) {
                it.post(NodeMachine.Event.Screen(true))
                it.resume()
            } else {
                it.setPresence(false)
            }
        }
    }

    fun beginJoin() {
        SignInService.start(app)
        join.begin()
    }

    fun apply() {
        keeper.apply()
    }

    private fun joined(link: LinkSession) {
        val mac = link.peer.record
        book.put(mac)
        link.peer.directory?.mapNotNull(Device::fromJson)?.let { book.applyDirectory(mac.id, deviceId, it) }
        link.close()
        syncNodes()
        node(mac.id)?.allowed(mac)
        apply()
    }

    @Synchronized fun syncNodes() {
        val devices = book.all().sortedBy { if (it.kind == NodeKind.MAC) 0 else 1 }
        val have = nodesFlow.value.associateBy { it.id }
        val next = devices.map { d ->
            have[d.id]?.also { if (it.device.value != d) it.recordChanged(d) } ?: NodeClient(
                d, app.scope, standIn?.dialer ?: dialer, raiseSigner = raiseSigner,
                onRecord = { book.put(it) },
                records = { book.all() },
                onKeyChanged = { id, at -> book.get(id)?.takeIf { it.kind == NodeKind.MAC }?.let { book.put(it.copy(keyChangedAt = at)) } },
                onDirectory = { records ->
                    book.applyDirectory(d.id, deviceId, records)
                    syncNodes()
                    val named = records.filter { it.kind == NodeKind.BOX }.map { it.id }.toSet()
                    nodesFlow.value.filter { it.id in named }.forEach(NodeClient::named)
                    nodesFlow.value.filter { it.device.value.kind == NodeKind.BOX && (it.state.value as? NodeMachine.State.Away)?.why == NodeMachine.AwayWhy.OFF }
                        .forEach { it.post(NodeMachine.Event.Trigger) }
                },
                logs = { app.log.read() },
                onLogsAsked = {
                    app.log.info("logs", "node" to shortId(d.id), "kind" to "asked")
                    say("Kore asked for this phone's logs")
                },
                onRevoked = { app.scope.launch { revokedBy(d.id) } },
                onResumed = { ms, how -> app.log.info("resume", "node" to shortId(d.id), "ms" to ms, "kind" to how) },
            ).also { client ->
                app.scope.launch {
                    client.state.collect { s ->
                        app.log.info("node", "node" to shortId(d.id), "kind" to d.kind.wire, "state" to NodeMachine.label(s),
                            "why" to (s as? NodeMachine.State.Away)?.why?.let(NodeMachine::label), "reason" to (s as? NodeMachine.State.Denied)?.reason,
                            "attempt" to (s as? NodeMachine.State.Away)?.attempt)
                    }
                }
                app.scope.launch {
                    client.welcome.collect { w ->
                        if (w == null) return@collect
                        val caps = dev.kore.phone.ui.Offers.caps(w)
                        if (prefs.getStringSet(capsKey(d.id), null) != caps) prefs.edit().putStringSet(capsKey(d.id), caps).apply()
                    }
                }
                if (keeper.running) client.start()
                val notifier = Notifier(app, d.id.toString(), attnOnce) { if (many) client.name else null }
                notifiers[d.id] = notifier to app.scope.launch {
                    launch { client.attention.collect { notifier.handle(it, client.chatOnScreen) } }
                    client.serviceAsks.collect { asks ->
                        notifier.services(asks, onScreen)
                        services.changed(client, asks)
                    }
                }
            }
        }
        (have.keys - next.map { it.id }.toSet()).forEach { id ->
            have[id]?.close()
            prefs.edit().remove(capsKey(id)).apply()
            notifiers.remove(id)?.let { (n, job) -> job.cancel(); n.clearAll() }
        }
        nodesFlow.update { next }
    }

    private fun renewRaiseKey(pub: ByteArray) {
        for (node in nodesFlow.value.filter { it.device.value.kind == NodeKind.MAC }) app.scope.launch {
            say("New fingerprint: Allow it on ${node.name}")
            val r = node.raiseKey(pub)
            say(if (r["ok"]?.toString() == "true") "${node.name} took the new fingerprint" else "${node.name} didn't take the new fingerprint")
        }
    }

    private fun shortId(id: UUID): String = id.toString().take(8)

    private fun say(text: String) {
        val a = app.frontActivity ?: return
        a.runOnUiThread { dev.kore.phone.ui.Quiet.say(a, text) }
    }

    private fun revokedBy(mac: UUID) {
        val others = nodesFlow.value.filter {
            it.device.value.kind == NodeKind.MAC && it.id != mac && it.state.value != NodeMachine.State.Removed
        }
        if (others.isNotEmpty() || leaving?.isActive == true) return
        app.log.info("join", "step" to "removed", "node" to shortId(mac))
        say("Removed from KoreNet on your Mac · this phone left it")
        join.cancel()
        forgetAll()
    }

    fun removeLostMac(mac: UUID, name: String) {
        app.scope.launch {
            val boxes = nodesFlow.value.filter { it.device.value.kind == NodeKind.BOX && it.state.value == NodeMachine.State.Up }
            if (boxes.isEmpty()) return@launch say("No box is reachable now · try again when one is")
            var took = 0
            for (box in boxes) {
                val r = box.raise(mac.toString(), REVOKE_MAC)
                val ok = r["ok"]?.toString() == "true"
                app.log.info("revoke", "node" to shortId(box.id), "mac" to shortId(mac), "ok" to ok)
                if (ok) took++
            }
            say(if (took == boxes.size) "$name removed from ${if (took == 1) boxes[0].name else "$took boxes"}"
                else "$name removed from $took of ${boxes.size} boxes · try again for the rest")
        }
    }

    fun forget(id: UUID) {
        book.remove(id)
        syncNodes()
        if (!joined) apply()
    }

    fun leave() {
        if (leaving?.isActive == true) return
        val macs = nodesFlow.value.filter { it.device.value.kind == NodeKind.MAC }
        app.log.info("join", "step" to "leave", "n" to macs.size)
        join.cancel()
        leaving = app.scope.launch {
            coroutineScope { macs.forEach { launch { it.leave() } } }
            forgetAll()
        }
    }

    private fun forgetAll() {
        val devices = book.all().size
        nodesFlow.value.forEach(NodeClient::close)
        notifiers.values.forEach { (n, job) -> job.cancel(); n.clearAll() }
        notifiers.clear()
        nodesFlow.value = emptyList()
        book.clear()
        keeper.leave()
        IdentityKey.forget()
        raiseKey.forget()
        prefs.edit().remove("device").apply()
        app.log.info("leave", "state" to "cleared", "kind" to "tailnet-logout,identity,raise-key,device-book", "count" to devices)
    }

    private val installId: String
        get() = prefs.getString("install", null) ?: UUID.randomUUID().toString().also { prefs.edit().putString("install", it).apply() }

    private fun hostname(): String = hostnameFor(Build.MODEL, installId)

    companion object {
        const val REVOKE_MAC = "devices.revoke"

        // Tailscale appends "-1" to duplicate hostnames; one name per install avoids it.
        fun hostnameFor(model: String?, install: String): String {
            val m = (model ?: "phone").lowercase().replace(Regex("[^a-z0-9]+"), "-").trim('-').take(24).ifEmpty { "phone" }
            val tag = install.lowercase().filter { it in "0123456789abcdef" }.take(4).padEnd(4, '0')
            return "kore-$m-$tag"
        }
    }

    private fun load(): List<Device> = runCatching {
        (Json.parseToJsonElement(bookFile.readText()) as JsonArray).mapNotNull { (it as? JsonObject)?.let(Device::fromJson) }
    }.getOrDefault(emptyList())

    private fun save(devices: List<Device>) {
        runCatching {
            val tmp = File(bookFile.path + ".tmp")
            tmp.writeText(JsonArray(devices.map { it.toJson(local = true) }).toString())
            tmp.renameTo(bookFile)
        }
    }
}
