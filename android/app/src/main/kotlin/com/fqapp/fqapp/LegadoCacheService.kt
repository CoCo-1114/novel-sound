package com.fqapp.fqapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel

/** Keeps the Flutter worker runnable during an explicit Legado cache batch. */
class LegadoCacheService : Service() {
    // All plugin, service and notification action callbacks run on the main thread.
    companion object {
        private const val TAG = "LegadoCacheService"
        private const val CHANNEL_ID = "legado_cache"
        private const val NOTICE = 0x41A2
        private const val START = "com.fqapp.fqapp.cache.START"
        private val handler = Handler(Looper.getMainLooper())
        private val controls = LegadoCacheControls()
        private var owner: MethodChannel? = null
        private var active: LegadoCacheService? = null
        private var interruptedSession: String? = null
        private val waiting = mutableListOf<MethodChannel.Result>()
        private val startDeadline = Runnable { clear("书源缓存服务启动超时") }

        internal fun update(
            context: Context,
            channel: MethodChannel,
            progress: LegadoCacheProgress,
            result: MethodChannel.Result,
        ) {
            // Progress already queued in Flutter can cross the timeout message.
            // Do not restart a timed-out dataSync job before its explicit stop.
            if (interruptedSession == progress.session) {
                result.error("FOREGROUND_UNAVAILABLE", "后台缓存服务已停止", null)
                return
            }
            if (owner !== channel && owner != null) clear()
            if (owner == null && progress.running == 0) {
                // Restoring a paused queue must not start a background service.
                result.success(null)
                return
            }
            owner = channel
            val changed = controls.update(progress)
            active?.let {
                it.render(immediate = changed)
                result.success(null)
                return
            }
            // Acknowledge the first update only after startForeground succeeds.
            waiting.add(result)
            if (waiting.size > 1) return
            try {
                val intent = Intent(context, LegadoCacheService::class.java).setAction(START)
                ContextCompat.startForegroundService(context, intent)
                handler.postDelayed(startDeadline, 5_000L)
            } catch (error: RuntimeException) {
                Log.w(TAG, "Cannot start cache service", error)
                clear("无法启动后台缓存服务")
            }
        }

        internal fun stop(channel: MethodChannel) {
            if (owner == null || channel === owner) {
                interruptedSession = null
                clear()
            }
        }

        internal fun refresh(channel: MethodChannel) {
            if (channel === owner) active?.render(immediate = true)
        }

        private fun reply(error: String? = null) {
            handler.removeCallbacks(startDeadline)
            for (result in waiting) {
                if (error == null) result.success(null)
                else result.error("FOREGROUND_UNAVAILABLE", error, null)
            }
            waiting.clear()
        }

        private fun clear(error: String? = null) {
            owner = null
            controls.clear()
            val service = active
            active = null
            service?.finish()
            reply(error)
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var lastPost = 0L
    private val postLatest = Runnable { postNotification() }
    private val manager get() = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action == START) {
            if (active !== this) startBatch()
        } else if (active !== this) {
            // A stale action may arrive after the isolate or its task has gone.
            stopSelf(startId)
        } else if (action != null && controls.accepts(action, intent.data?.schemeSpecificPart)) {
            sendAction(action)
        }
        return START_NOT_STICKY
    }

    private fun startBatch() {
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID,
                        getString(R.string.legado_cache_channel),
                        NotificationManager.IMPORTANCE_LOW,
                    ).apply { setShowBadge(false) },
                )
            }
            // Even a tiny batch can finish before Android delivers START.
            // Fulfil the foreground contract before stopping in that case.
            val type = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC else 0
            ServiceCompat.startForeground(this, NOTICE, notification(), type)
        } catch (error: RuntimeException) {
            Log.w(TAG, "Cannot enter foreground", error)
            clear("无法开启前台缓存")
            stopSelf()
            return
        }
        if (owner == null) {
            finish()
            return
        }
        active = this
        lastPost = SystemClock.elapsedRealtime()
        updateWakeLock()
        reply()
    }

    private fun sendAction(action: String) {
        val session = controls.progress?.session ?: return
        owner?.invokeMethod("action", mapOf("session" to session, "action" to action))
    }

    private fun render(immediate: Boolean) {
        updateWakeLock()
        handler.removeCallbacks(postLatest)
        val delay = lastPost + 500L - SystemClock.elapsedRealtime()
        if (immediate || delay <= 0) postNotification() else handler.postDelayed(postLatest, delay)
    }

    private fun postNotification() {
        if (active !== this) return
        lastPost = SystemClock.elapsedRealtime()
        try {
            manager.notify(NOTICE, notification())
        } catch (error: RuntimeException) {
            Log.w(TAG, "Cannot refresh cache notification", error)
        }
    }

    private fun notification(): Notification {
        val open = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val genericTitle = getString(R.string.legado_cache_channel)
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentIntent(PendingIntent.getActivity(this, NOTICE, open, PendingIntent.FLAG_IMMUTABLE))
            .setContentTitle(genericTitle)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setOngoing(true)
            .setSilent(true)
        val status = controls.progress ?: return builder.build()
        val multiple = status.books > 1
        val title = if (multiple) {
            getString(R.string.legado_cache_multi, status.books)
        } else {
            status.title.ifBlank { genericTitle }
        }
        val running = status.running > 0
        val text = if (running) R.string.legado_cache_running else R.string.legado_cache_paused
        val toggle = when {
            multiple && running -> R.string.legado_cache_pause_all
            multiple -> R.string.legado_cache_resume_all
            running -> R.string.legado_cache_pause
            else -> R.string.legado_cache_resume
        }
        val cancel = if (multiple) R.string.legado_cache_cancel_all else R.string.legado_cache_cancel
        return builder.setContentTitle(title)
            .setContentText(getString(text, status.completed, status.total))
            .setProgress(100, status.percent, status.total == 0)
            .addAction(0, getString(toggle), actionIntent(status.toggle))
            .addAction(0, getString(cancel), actionIntent("cancel"))
            .build()
    }

    private fun actionIntent(action: String): PendingIntent {
        // Intent extras do not participate in PendingIntent identity. Put an
        // opaque generation in the URI, never a book name or source address.
        val intent = Intent(this, LegadoCacheService::class.java)
            .setAction(action)
            .setData(Uri.fromParts("fqcache", controls.buttonId, null))
        return PendingIntent.getService(this, NOTICE, intent, PendingIntent.FLAG_IMMUTABLE)
    }

    private fun updateWakeLock() {
        if (controls.progress?.running == 0) {
            releaseWakeLock()
            return
        }
        if (wakeLock?.isHeld == true) return
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "fqapp:legado-cache").apply {
                setReferenceCounted(false)
                acquire(30 * 60_000L)
            }
        } catch (error: RuntimeException) {
            Log.w(TAG, "Cannot keep cache worker awake", error)
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    private fun finish() {
        handler.removeCallbacks(postLatest)
        releaseWakeLock()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun interrupted() {
        interruptedSession = controls.progress?.session
        try {
            sendAction("timeout")
        } finally {
            clear()
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        if (active === this) interrupted() else finish()
    }

    override fun onDestroy() {
        handler.removeCallbacks(postLatest)
        releaseWakeLock()
        if (active === this) {
            // Unexpected destruction cannot leave Dart holding a live lease.
            active = null
            interrupted()
        }
        super.onDestroy()
    }
}
