package com.fqapp.fqapp

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Hosts the login described by an installed source in its own browser session. */
class SourceLoginPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private class Operation(
        val profile: String,
        val login: Boolean,
        val result: MethodChannel.Result,
    ) {
        var dialog: SourceLoginDialog? = null
        var worker: SourceLoginWorker? = null
        var clearingProfile = false
        var cancelled = false
        val cancelReplies = mutableListOf<MethodChannel.Result>()
    }

    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private lateinit var sessions: SharedPreferences
    private var binding: ActivityPluginBinding? = null
    private var active: Operation? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        sessions = context.getSharedPreferences("source_login_sessions", Context.MODE_PRIVATE)
        channel = MethodChannel(binding.binaryMessenger, "fqapp/source_login")
        channel.setMethodCallHandler(this)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { this.binding = binding }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        binding = null
        active?.takeIf { it.login }?.let(::cancel)
    }

    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        active?.let(::cancel)
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in listOf("login", "clearSession", "cancelLogin")) {
            result.notImplemented()
            return
        }
        val name = call.argument<String>("profile")
        if (name == null || !SOURCE_LOGIN_PROFILE.matches(name)) {
            result.error("INVALID_LOGIN", "登录配置无效", null)
            return
        }
        if (call.method == "cancelLogin") {
            val operation = active
            if (operation?.login == true && operation.profile == name) {
                operation.cancelReplies.add(result)
                cancel(operation)
            } else {
                result.success(null)
            }
            return
        }
        if (active != null) {
            result.error("LOGIN_BUSY", "登录窗口正在处理", null)
            return
        }

        val login = call.method == "login"
        val supportsProfiles = try {
            WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)
        } catch (_: RuntimeException) {
            false
        }
        val supportsWorker = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        val operation = Operation(name, login, result)
        if (!login) {
            active = operation
            clearSession(operation, supportsProfiles)
            return
        }
        val spec = SourceLoginSpec.read(
            call.argument("title"), call.argument("entryUrl"), call.argument("cookieUrl"),
            call.argument("navigationHosts"), call.argument("sessionCookies"),
        )
        if (spec == null) {
            result.error("INVALID_LOGIN", "登录配置无效", null)
            return
        }
        if (binding?.activity == null) {
            result.error("NO_ACTIVITY", "应用窗口不可用", null)
            return
        }
        val dark = call.argument<Boolean>("dark")
        val eink = call.argument<Boolean>("eink") == true
        active = operation
        when {
            supportsProfiles -> {
                if (sessions.getBoolean(profileClearKey(name), false)) {
                    clearProfile(operation) { showProfile(operation, spec, dark, eink) }
                } else {
                    showProfile(operation, spec, dark, eink)
                }
            }
            supportsWorker -> showWorker(operation, spec, dark, eink)
            else -> finish(operation, "UNSUPPORTED_WEBVIEW", "当前系统 WebView 不支持独立登录会话，请更新 WebView")
        }
    }

    private fun showProfile(operation: Operation, spec: SourceLoginSpec, dark: Boolean?, eink: Boolean) {
        val activity = binding?.activity
        if (activity == null) {
            finish(operation, "NO_ACTIVITY", "应用窗口不可用")
            return
        }
        try {
            val profile = ProfileStore.getInstance().getOrCreateProfile(operation.profile)
            val dialog = SourceLoginDialog(
                activity, spec, dark, eink, profile.cookieManager,
                configureBrowser = { WebViewCompat.setProfile(it, operation.profile) },
            ) { cookie -> finish(operation, cookie = cookie) }
            operation.dialog = dialog
            dialog.show()
        } catch (_: RuntimeException) {
            finish(operation, "LOGIN_FAILED", "无法打开登录窗口")
        }
    }

    private fun showWorker(operation: Operation, spec: SourceLoginSpec, dark: Boolean?, eink: Boolean) {
        val name = operation.profile
        val show = {
            sessions.edit().putBoolean(workerUsedKey(name), true).apply()
            runWorker(operation, spec, dark, eink) { success, cookie ->
                if (success) finish(operation, cookie = cookie)
                else finish(operation, "LOGIN_FAILED", "无法打开登录窗口，请重试")
            }
        }
        if (sessions.getBoolean(workerClearKey(name), false)) {
            clearWorker(operation, show)
        } else {
            show()
        }
    }

    private fun clearSession(operation: Operation, supportsProfiles: Boolean) {
        val name = operation.profile
        val usedWorker = sessions.getBoolean(workerUsedKey(name), false)
        // Keep a pending clear when a WebView update changes which browser backend is available.
        sessions.edit().putBoolean(profileClearKey(name), true)
            .putBoolean(workerClearKey(name), usedWorker).apply()

        val clearCompatibility = {
            if (usedWorker) clearWorker(operation) { finish(operation) }
            else finish(operation)
        }
        if (supportsProfiles) clearProfile(operation, clearCompatibility)
        else clearCompatibility()
    }

    private fun clearProfile(operation: Operation, complete: () -> Unit) {
        fun cleared(success: Boolean) {
            operation.clearingProfile = false
            if (success) sessions.edit().remove(profileClearKey(operation.profile)).apply()
            when {
                operation.cancelled -> finish(operation)
                success -> complete()
                else -> finish(operation, "LOGOUT_FAILED", "无法清理书源登录会话，请重试")
            }
        }

        operation.clearingProfile = true
        try {
            val profile = ProfileStore.getInstance().getProfile(operation.profile)
            if (profile == null) cleared(true)
            else clearSourceLoginSession(profile.cookieManager, profile.webStorage, ::cleared)
        } catch (_: RuntimeException) {
            cleared(false)
        }
    }

    private fun clearWorker(operation: Operation, complete: () -> Unit) {
        runWorker(operation, null, null, false) { success, _ ->
            if (success) {
                sessions.edit().remove(workerUsedKey(operation.profile))
                    .remove(workerClearKey(operation.profile)).apply()
                complete()
            } else {
                finish(operation, "LOGOUT_FAILED", "无法清理书源登录会话，请重试")
            }
        }
    }

    private fun runWorker(
        operation: Operation, spec: SourceLoginSpec?, dark: Boolean?, eink: Boolean,
        complete: (Boolean, String?) -> Unit,
    ) {
        val worker = SourceLoginWorker(context, { request ->
            val activity = checkNotNull(binding?.activity)
            check(!activity.isFinishing && !activity.isDestroyed)
            activity.startActivity(
                Intent(activity, SourceLoginWorkerActivity::class.java).putExtra(SOURCE_LOGIN_REQUEST, request),
            )
        }) { success, cookie ->
            operation.worker = null
            if (operation.cancelled) finish(operation)
            else complete(success, cookie)
        }
        operation.worker = worker
        worker.start(operation.profile, spec, dark, eink)
    }

    private fun cancel(operation: Operation) {
        operation.cancelled = true
        val worker = operation.worker
        if (worker != null) worker.cancel()
        else if (!operation.clearingProfile) finish(operation)
    }

    private fun finish(
        operation: Operation, code: String? = null, message: String? = null, cookie: String? = null,
    ) {
        if (active !== operation) return
        val closed = runCatching { operation.dialog?.dismiss() }.isSuccess
        active = null
        when {
            operation.cancelled -> operation.result.success(null)
            code != null -> operation.result.error(code, message, null)
            !closed -> operation.result.error("LOGIN_FAILED", "无法保存书源登录会话", null)
            else -> operation.result.success(cookie)
        }
        operation.cancelReplies.forEach { it.success(null) }
    }

    private fun profileClearKey(name: String) = "clear_profile:$name"
    private fun workerClearKey(name: String) = "clear_worker:$name"
    private fun workerUsedKey(name: String) = "used_worker:$name"
}
