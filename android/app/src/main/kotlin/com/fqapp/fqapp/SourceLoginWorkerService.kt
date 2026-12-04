package com.fqapp.fqapp

import android.app.Activity
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.Process
import android.os.RemoteException
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebView

/** Lives with the login activity in the private :source_login process. */
class SourceLoginWorkerService : Service() {
    private val messenger = Messenger(Handler(Looper.getMainLooper()) { message ->
        receive(message)
        true
    })
    private var request: String? = null
    private var reply: Messenger? = null
    private var spec: SourceLoginSpec? = null
    private var dark: Boolean? = null
    private var eink = false
    private var activity: Activity? = null
    private var dialog: SourceLoginDialog? = null
    private var reported = false

    override fun onCreate() {
        super.onCreate()
        current = this
    }

    override fun onBind(intent: Intent): IBinder = messenger.binder

    override fun onUnbind(intent: Intent): Boolean {
        stopWorker()
        return false
    }

    private fun receive(message: Message) {
        val id = message.data.getString(SOURCE_LOGIN_REQUEST) ?: return
        if (request != null || message.what !in SOURCE_LOGIN_OPEN..SOURCE_LOGIN_CLEAR) return
        request = id
        reply = message.replyTo
        val args = message.data
        val profile = args.getString("profile")
        if (profile == null || !SOURCE_LOGIN_PROFILE.matches(profile) ||
            Build.VERSION.SDK_INT < Build.VERSION_CODES.P
        ) {
            report(false)
            return
        }
        try {
            // The main process binds this service before launching the activity.
            // No component in this process can initialize WebView before this call.
            WebView.setDataDirectorySuffix(profile)
            if (message.what == SOURCE_LOGIN_CLEAR) {
                clearSourceLoginSession(CookieManager.getInstance(), WebStorage.getInstance()) {
                    report(it)
                }
                return
            }
            spec = SourceLoginSpec.read(
                args.getString("title"), args.getString("entryUrl"), args.getString("cookieUrl"),
                args.getStringArrayList("navigationHosts"), args.getStringArrayList("sessionCookies"),
            )
            if (spec == null) {
                report(false)
                return
            }
            dark = if (args.containsKey("dark")) args.getBoolean("dark") else null
            eink = args.getBoolean("eink")
            send(SOURCE_LOGIN_SHOW)
        } catch (_: RuntimeException) {
            report(false)
        }
    }

    internal fun open(window: Activity, id: String?) {
        val login = spec
        if (id == null || id != request || login == null || activity != null || reported) {
            window.finish()
            return
        }
        activity = window
        try {
            val cookies = CookieManager.getInstance()
            cookies.setAcceptCookie(true)
            val loginDialog = SourceLoginDialog(window, login, dark, eink, cookies) { cookie ->
                report(closeWindow(), cookie)
            }
            dialog = loginDialog
            loginDialog.show()
            send(SOURCE_LOGIN_SHOWN)
        } catch (_: RuntimeException) {
            closeWindow()
            report(false)
        }
    }

    internal fun closed(window: Activity) {
        if (activity === window) report(closeWindow())
    }

    private fun closeWindow(): Boolean {
        val window = activity
        activity = null
        val closed = runCatching { dialog?.dismiss() }.isSuccess
        dialog = null
        window?.finish()
        return closed
    }

    private fun report(success: Boolean, cookie: String? = null) {
        if (reported) return
        reported = true
        send(SOURCE_LOGIN_RESULT, Bundle().apply {
            putBoolean("success", success)
            if (success && cookie != null) putString("cookie", cookie)
        })
    }

    private fun send(what: Int, extras: Bundle = Bundle()) {
        extras.putString(SOURCE_LOGIN_REQUEST, request)
        try {
            val host = reply ?: return stopWorker()
            host.send(Message.obtain(null, what).apply { data = extras })
        } catch (_: RemoteException) {
            stopWorker()
        }
    }

    private fun stopWorker() {
        closeWindow()
        // The last binding is gone, so Android will not restart this process.
        // The host still watches its binder and waits for death before rebinding.
        Process.killProcess(Process.myPid())
    }

    internal companion object {
        var current: SourceLoginWorkerService? = null
            private set
    }
}

class SourceLoginWorkerActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val worker = SourceLoginWorkerService.current
        if (worker == null) finish()
        else worker.open(this, intent.getStringExtra(SOURCE_LOGIN_REQUEST))
    }

    override fun onDestroy() {
        SourceLoginWorkerService.current?.closed(this)
        super.onDestroy()
    }
}
