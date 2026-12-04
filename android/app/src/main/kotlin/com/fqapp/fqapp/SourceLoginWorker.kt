package com.fqapp.fqapp

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import java.nio.file.Files
import java.util.UUID
import kotlin.concurrent.thread

internal const val SOURCE_LOGIN_REQUEST = "source_login_request"
internal const val SOURCE_LOGIN_OPEN = 1
internal const val SOURCE_LOGIN_CLEAR = 2
internal const val SOURCE_LOGIN_SHOW = 3
internal const val SOURCE_LOGIN_SHOWN = 4
internal const val SOURCE_LOGIN_RESULT = 5

/** One request per worker process, since a WebView data directory cannot change in place. */
internal class SourceLoginWorker(
    private val context: Context,
    private val show: (String) -> Unit,
    private val complete: (Boolean, String?) -> Unit,
) : ServiceConnection {
    private data class Outcome(val success: Boolean, val cookie: String? = null)

    private val id = UUID.randomUUID().toString()
    private val handler = Handler(Looper.getMainLooper())
    private val reply = Messenger(Handler(Looper.getMainLooper()) { message ->
        if (message.data.getString(SOURCE_LOGIN_REQUEST) == id && outcome == null && !finished) {
            when (message.what) {
                SOURCE_LOGIN_SHOW -> {
                    try {
                        show(id)
                    } catch (_: RuntimeException) {
                        stop(Outcome(false))
                    }
                }
                SOURCE_LOGIN_SHOWN -> handler.removeCallbacks(startTimeout)
                SOURCE_LOGIN_RESULT -> stop(
                    Outcome(message.data.getBoolean("success"), message.data.getString("cookie")),
                )
            }
        }
        true
    })
    private val startTimeout = Runnable { stop(Outcome(false)) }
    private val stopTimeout = Runnable { finish(Outcome(false)) }
    private val death = IBinder.DeathRecipient {
        handler.post { finish(outcome ?: Outcome(false)) }
    }
    private var binder: IBinder? = null
    private var request: Message? = null
    private var bound = false
    private var finished = false
    private var outcome: Outcome? = null
    private var profileToClear: String? = null

    fun start(profile: String, spec: SourceLoginSpec?, dark: Boolean?, eink: Boolean) {
        if (spec == null) profileToClear = profile
        request = message(if (spec == null) SOURCE_LOGIN_CLEAR else SOURCE_LOGIN_OPEN).apply {
            data.putString("profile", profile)
            spec?.writeTo(data)
            if (dark != null) data.putBoolean("dark", dark)
            data.putBoolean("eink", eink)
        }
        bound = try {
            context.bindService(
                Intent(context, SourceLoginWorkerService::class.java), this, Context.BIND_AUTO_CREATE,
            )
        } catch (_: RuntimeException) {
            false
        }
        if (bound) handler.postDelayed(startTimeout, TIMEOUT_MS) else finish(Outcome(false))
    }

    fun cancel() {
        profileToClear = null
        stop(Outcome(true))
    }

    override fun onServiceConnected(name: ComponentName, service: IBinder) {
        if (finished || binder != null) return
        try {
            service.linkToDeath(death, 0)
            binder = service
            if (outcome == null) {
                Messenger(service).send(checkNotNull(request))
                request = null
            } else {
                releaseService()
            }
        } catch (_: RemoteException) {
            finish(outcome ?: Outcome(false))
        }
    }

    override fun onServiceDisconnected(name: ComponentName) = finish(outcome ?: Outcome(false))

    override fun onBindingDied(name: ComponentName) = finish(outcome ?: Outcome(false))

    override fun onNullBinding(name: ComponentName) = finish(Outcome(false))

    private fun message(what: Int): Message = Message.obtain(null, what).apply {
        replyTo = reply
        data.putString(SOURCE_LOGIN_REQUEST, id)
    }

    private fun stop(result: Outcome) {
        if (outcome != null || finished) return
        outcome = result
        handler.removeCallbacks(startTimeout)
        handler.postDelayed(stopTimeout, TIMEOUT_MS)
        if (binder != null) releaseService()
    }

    private fun releaseService() {
        if (bound) {
            bound = false
            context.unbindService(this)
        }
    }

    private fun finish(result: Outcome) {
        if (finished) return
        finished = true
        handler.removeCallbacks(startTimeout)
        handler.removeCallbacks(stopTimeout)
        binder?.let { runCatching { it.unlinkToDeath(death, 0) } }
        binder = null
        request = null
        releaseService()
        val profile = profileToClear
        if (!result.success || profile == null) {
            complete(result.success, result.cookie)
            return
        }
        // The platform's WebStorage deletion has no completion callback. Once
        // the worker is dead, remove its Chromium data and cache directories.
        thread(name = "source-login-clear") {
            val cleared = runCatching {
                require(SOURCE_LOGIN_PROFILE.matches(profile))
                val name = "webview_$profile"
                for (directory in listOf(
                    context.getDir(name, Context.MODE_PRIVATE),
                    context.cacheDir.resolve(name),
                )) {
                    if (directory.exists()) {
                        Files.walk(directory.toPath()).use { paths ->
                            paths.sorted(Comparator.reverseOrder()).forEach { Files.deleteIfExists(it) }
                        }
                    }
                }
            }.isSuccess
            handler.post { complete(cleared, null) }
        }
    }

    private companion object {
        const val TIMEOUT_MS = 15_000L
    }
}
