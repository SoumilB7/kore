package dev.kore.phone.background

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import dev.kore.phone.R
import dev.kore.phone.ui.JoinActivity

// tsnet keeps the pending node key in memory only; OEM freezers kill the app behind the browser.
class SignInService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private val limit = Runnable { stopSelf() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Signing in", NotificationManager.IMPORTANCE_LOW).apply {
                setShowBadge(false)
                setSound(null, null)
            }
        )
        val front = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setClass(this, JoinActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val back = PendingIntent.getActivity(this, 0, front, PendingIntent.FLAG_IMMUTABLE)
        val note = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notify).setColor(ACCENT)
            .setContentTitle("Signing in to Tailscale…")
            .setContentIntent(back)
            .setOngoing(true)
            .setLocalOnly(true)
            .setOnlyAlertOnce(true)
            .build()
        try {
            startForeground(ID, note, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } catch (e: Exception) {
            android.util.Log.w("kore", "sign-in: no foreground service (${e::class.simpleName})")
            stopSelf()
            return START_NOT_STICKY
        }
        main.removeCallbacks(limit)
        main.postDelayed(limit, LIMIT_MS)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        main.removeCallbacks(limit)
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "signin"
        private const val ID = 8
        const val LIMIT_MS = 10 * 60_000L

        // Android 12+ refuses to start a foreground service from the background.
        fun start(context: Context) = runCatching { context.startForegroundService(Intent(context, SignInService::class.java)) }
            .onFailure { android.util.Log.w("kore", "sign-in: service not started (${it::class.simpleName})") }
        fun stop(context: Context) = runCatching { context.stopService(Intent(context, SignInService::class.java)) }
    }
}
