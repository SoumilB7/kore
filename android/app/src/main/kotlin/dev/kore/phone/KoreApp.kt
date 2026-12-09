package dev.kore.phone

import android.app.Activity
import android.app.Application
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

class KoreApp : Application() {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO + CoroutineExceptionHandler { _, e -> android.util.Log.w("kore", "background: ${e::class.simpleName}") })

    val mesh by lazy { Mesh(this) }
    val log by lazy { dev.kore.link.log.PhoneLog(java.io.File(noBackupFilesDir, "logs")) }
    val seen by lazy { dev.kore.phone.ui.SeenBook(getSharedPreferences("seen", MODE_PRIVATE)) }
    @Volatile var chatClip: dev.kore.phone.ui.ChatCopy.Clip? = null
    val pins by lazy { dev.kore.phone.ui.PinBook(getSharedPreferences("pins", MODE_PRIVATE)) }

    val debuggable get() = applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0

    var screenshotsAllowed: Boolean
        get() = getSharedPreferences("kore", MODE_PRIVATE).getBoolean("screenshots", ScreenPrivacy.SCREENSHOTS_DEFAULT)
        set(value) = getSharedPreferences("kore", MODE_PRIVATE).edit().putBoolean("screenshots", value).apply()

    @Volatile private var front: java.lang.ref.WeakReference<Activity>? = null
    val frontActivity: Activity? get() = front?.get()

    fun focus(node: String?, chat: String? = null) {
        mesh.nodes.value.forEach { n -> if (n.id.toString() == node) n.setPresence(true, chat) else n.setPresence(true) }
    }

    private var started = 0
    @Volatile private var picking = false

    fun awayForPick() { picking = true }
    private val main = Handler(Looper.getMainLooper())
    private val offScreen = Runnable {
        log.info("screen", "on" to false)
        mesh.onScreen(false)
    }

    override fun onCreate() {
        super.onCreate()
        val before = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, e ->
            runCatching { log.crash(e, thread.name) }
            before?.uncaughtException(thread, e)
        }
        log.info("start", "version" to runCatching { packageManager.getPackageInfo(packageName, 0).versionName }.getOrNull())
        registerReceiver(object : android.content.BroadcastReceiver() {
            override fun onReceive(c: android.content.Context, i: android.content.Intent) {
                if (started > 0) mesh.nodes.value.forEach { it.reconnectNow() }
            }
        }, android.content.IntentFilter().apply {
            addAction(android.content.Intent.ACTION_SCREEN_ON)
            addAction(android.content.Intent.ACTION_USER_PRESENT)
        }, android.content.Context.RECEIVER_NOT_EXPORTED)
        registerActivityLifecycleCallbacks(object : ActivityLifecycleCallbacks {
            override fun onActivityCreated(a: Activity, b: Bundle?) {
                if (ScreenPrivacy.secure(screenshotsAllowed)) {
                    a.window.setFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE, android.view.WindowManager.LayoutParams.FLAG_SECURE)
                }
                if (ScreenPrivacy.hiddenFromRecents(a is ChatContent) && android.os.Build.VERSION.SDK_INT >= 33) a.setRecentsScreenshotEnabled(false)
            }
            override fun onActivityPostCreated(a: Activity, b: Bundle?) = dev.kore.phone.ui.fitBars(a)
            override fun onActivityStarted(a: Activity) {
                if (started++ == 0) {
                    picking = false
                    main.removeCallbacks(offScreen)
                    log.info("screen", "on" to true)
                    mesh.onScreen(true)
                }
            }
            override fun onActivityResumed(a: Activity) {
                front = java.lang.ref.WeakReference(a)
                mesh.services.showNext()
                val chat = if (a is dev.kore.phone.ui.ChatActivity) a.intent?.getStringExtra("chat") else null
                focus(a.nodeId, chat)
            }
            override fun onActivityPaused(a: Activity) { if (front?.get() === a) front = null }
            override fun onActivityStopped(a: Activity) {
                started = maxOf(0, started - 1)
                if (started == 0) main.postDelayed(offScreen, if (picking) PICK_GRACE_MS else OFF_SCREEN_GRACE_MS)
            }
            override fun onActivitySaveInstanceState(a: Activity, b: Bundle) = Unit
            override fun onActivityDestroyed(a: Activity) = Unit
        })
    }

    companion object {
        const val OFF_SCREEN_GRACE_MS = 5_000L
        const val PICK_GRACE_MS = 120_000L
    }
}

val Activity.kore: KoreApp get() = application as KoreApp

val Activity.nodeId: String? get() = intent?.getStringExtra("node") ?: kore.mesh.nodes.value.firstOrNull()?.id?.toString()
