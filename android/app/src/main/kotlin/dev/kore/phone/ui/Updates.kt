package dev.kore.phone.ui

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import dev.kore.link.update.MacCopy
import dev.kore.link.update.RangedDownload
import dev.kore.link.update.ReleaseError
import dev.kore.link.update.ReleaseManifest
import dev.kore.link.update.ReleaseSigner
import dev.kore.link.update.UpdateCheck
import dev.kore.link.update.UpdateOffer
import dev.kore.phone.KoreApp
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch

object Updates {
    sealed class Status {
        data object Idle : Status()
        data object Checking : Status()
        data object UpToDate : Status()
        data class Available(val offer: UpdateOffer) : Status()
        data class Downloading(val percent: Int) : Status()
        data object Installing : Status()
        data class Problem(val line: String, val offer: UpdateOffer? = null) : Status()
    }

    fun offerOf(status: Status): UpdateOffer? = when (status) {
        is Status.Available -> status.offer
        is Status.Problem -> status.offer
        else -> null
    }

    val status = MutableStateFlow<Status>(Status.Idle)
    @Volatile private var lastCheck = 0L

    fun installed(context: Context): String = context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "0"

    fun check(context: Context, quiet: Boolean = false) {
        val now = System.currentTimeMillis()
        if (quiet && now - lastCheck < 24 * 3_600_000L) return
        lastCheck = now
        if (!quiet) {
            macsAsked.clear()
            status.value = Status.Checking
        }
        val found = try {
            val assets = UpdateCheck.assets(get(UpdateCheck.LATEST).decodeToString())
            val sums = assets["SHA256SUMS"]?.first ?: throw ReleaseError("the release has no SHA256SUMS")
            val sig = assets["SHA256SUMS.sig"]?.first ?: throw ReleaseError("the release has no SHA256SUMS.sig")
            val manifest = ReleaseManifest.verified(get(sums), get(sig))
            UpdateCheck.offer(assets, manifest, installed(context))?.let { Status.Available(it) } ?: if (quiet) Status.Idle else Status.UpToDate
        } catch (e: Exception) {
            if (quiet) Status.Idle else Status.Problem(if (e is ReleaseError) e.message ?: "Can't check" else "Can't reach GitHub")
        }
        val held = status.value
        if (quiet && (offerOf(held) != null || held is Status.Downloading || held is Status.Installing)) return
        status.value = found
    }

    private val macsAsked = java.util.Collections.synchronizedSet(HashSet<String>())
    @Volatile private var allowing: UpdateOffer? = null

    fun askedToAllow(offer: UpdateOffer) {
        allowing = offer
        status.value = Status.Available(offer)
    }

    fun allowed(canInstall: Boolean): UpdateOffer? {
        if (!canInstall) return null
        return allowing?.also { allowing = null }
    }

    fun resumed(app: KoreApp) {
        if (allowing == null) return
        allowed(app.packageManager.canRequestPackageInstalls())?.let { offer -> app.scope.launch { install(app, offer) } }
    }

    fun failed(offer: UpdateOffer, e: Exception, macHere: Boolean): Status {
        if (offer.url.startsWith(MacCopy.MAC) && !macHere) {
            macsAsked.remove(offer.url.removePrefix(MacCopy.MAC))
            return Status.Problem("Your Mac went away · Kore asks again once it's back")
        }
        if (e is ReleaseError) return Status.Problem(e.message ?: "The download didn't match.")
        return Status.Problem("The download stopped.", offer)
    }

    suspend fun checkMac(app: KoreApp, node: dev.kore.link.node.NodeClient) {
        if (status.value is Status.Available || status.value is Status.Downloading || status.value is Status.Installing) return
        if (!macsAsked.add(node.id.toString())) return
        val offer = try {
            MacCopy.offer({ part, offset -> node.appPiece(part, offset) }, installed(app), app.debuggable)
        } catch (e: Exception) {
            android.util.Log.w("kore", "update: ${node.name}'s copy refused (${e.message})")
            null
        } ?: return
        if (status.value !is Status.Available) status.value = Status.Available(offer.copy(url = MacCopy.MAC + node.id))
    }

    fun fromMac(app: KoreApp, offer: UpdateOffer): String? =
        if (offer.url.startsWith(MacCopy.MAC)) app.mesh.node(offer.url.removePrefix(MacCopy.MAC))?.name ?: "your Mac" else null

    suspend fun install(app: KoreApp, offer: UpdateOffer) {
        if (!app.packageManager.canRequestPackageInstalls()) {
            askedToAllow(offer)
            app.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${app.packageName}")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return
        }
        status.value = Status.Downloading(0)
        val dest = File(app.noBackupFilesDir, "update/kore-${offer.version}.apk").apply { parentFile?.mkdirs() }
        val progress = { got: Long -> status.value = Status.Downloading((got * 100 / maxOf(1, offer.size)).toInt()) }
        val file = try {
            if (offer.url.startsWith(MacCopy.MAC)) {
                val node = app.mesh.node(offer.url.removePrefix(MacCopy.MAC)) ?: throw java.io.IOException("that Mac isn't here")
                MacCopy.download({ part, offset -> node.appPiece(part, offset) }, offer, dest, progress)
            } else {
                RangedDownload(offer.url, offer.size, offer.sha256, dest).run(progress)
            }
        } catch (e: Exception) {
            status.value = failed(offer, e, !offer.url.startsWith(MacCopy.MAC) || app.mesh.node(offer.url.removePrefix(MacCopy.MAC)) != null)
            return
        }
        if (!sameSigner(app, file)) {
            file.delete()
            status.value = Status.Problem("That update isn't signed like this app. Not installed.")
            return
        }
        status.value = Status.Installing
        val installer = app.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply { setAppPackageName(app.packageName) }
        val id = installer.createSession(params)
        installer.openSession(id).use { session ->
            session.openWrite("kore.apk", 0, file.length()).use { out -> file.inputStream().use { it.copyTo(out) }; session.fsync(out) }
            val done = PendingIntent.getBroadcast(app, id, Intent(app, InstallResult::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)
            session.commit(done.intentSender)
        }
        file.delete()
    }

    private fun sameSigner(context: Context, apk: File): Boolean {
        val pm = context.packageManager
        val archive = pm.getPackageArchiveInfo(apk.path, PackageManager.GET_SIGNING_CERTIFICATES) ?: return false
        if (archive.packageName != context.packageName) return false
        val theirs = archive.signingInfo ?: return false
        val mine = pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo ?: return false
        val signers = if (theirs.hasMultipleSigners()) theirs.apkContentsSigners else theirs.signingCertificateHistory
        return ReleaseSigner.accepts(mine.apkContentsSigners.map { it.toByteArray() }, signers.map { it.toByteArray() })
    }

    private fun get(url: String): ByteArray {
        require(url.startsWith("https://"))
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 15_000
        c.readTimeout = 15_000
        c.setRequestProperty("Accept", "application/vnd.github+json")
        try {
            if (c.responseCode != 200) throw java.io.IOException("HTTP ${c.responseCode}")
            return c.inputStream.use { it.readBytes() }.also { require(it.size < 1 shl 20) }
        } finally {
            c.disconnect()
        }
    }
}

class InstallResult : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return
                context.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            PackageInstaller.STATUS_SUCCESS -> Updates.status.value = Updates.Status.Idle
            else -> Updates.status.value = Updates.Status.Problem(intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: "The update didn't install.")
        }
    }
}
