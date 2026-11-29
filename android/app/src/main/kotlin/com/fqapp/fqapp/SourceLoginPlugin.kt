package com.fqapp.fqapp

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.net.http.SslError
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.SslErrorHandler
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.webkit.Profile
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Hosts a package's declarative login flow in an isolated browser profile. */
class SourceLoginPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private var binding: ActivityPluginBinding? = null
    private var dialog: Dialog? = null
    private var webView: WebView? = null
    private var pending: MethodChannel.Result? = null
    private var profile: Profile? = null
    private var clearing = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "fqapp/source_login")
        channel.setMethodCallHandler(this)
    }
    override fun onAttachedToActivity(binding: ActivityPluginBinding) { this.binding = binding }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() { finish(null); binding = null }
    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        finish(null)
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val name = call.argument<String>("profile")
        if (name == null || !PROFILE.matches(name)) {
            result.error("INVALID_LOGIN", "登录配置无效", null)
            return
        }
        if (call.method == "cancelLogin") {
            if (profile?.name == name) finish(null)
            result.success(null)
            return
        }
        if (pending != null || clearing) {
            result.error("LOGIN_BUSY", "登录窗口正在处理", null)
            return
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            result.error("UNSUPPORTED_WEBVIEW", "当前系统 WebView 不支持独立登录会话", null)
            return
        }
        when (call.method) {
            "login" -> {
                val spec = LoginSpec.read(call)
                if (spec == null) {
                    result.error("INVALID_LOGIN", "登录配置无效", null)
                    return
                }
                try {
                    showLogin(name, spec, call.argument<Boolean>("dark"), call.argument<Boolean>("eink") == true, result)
                } catch (error: RuntimeException) {
                    if (pending != null) {
                        pending = null
                        finish(null)
                    }
                    result.error("LOGIN_FAILED", "无法打开登录窗口", null)
                }
            }
            "clearSession" -> {
                val session = ProfileStore.getInstance().getProfile(name)
                if (session == null) {
                    result.success(null)
                    return
                }
                clearing = true
                session.cookieManager.removeAllCookies {
                    session.cookieManager.flush()
                    session.webStorage.deleteAllData()
                    clearing = false
                    result.success(null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private data class LoginSpec(
        val title: String,
        val entryUrl: String,
        val cookieUrl: String,
        val hosts: Set<String>,
        val sessionCookies: Set<String>,
    ) {
        fun allows(url: Uri): Boolean {
            val host = url.host?.lowercase() ?: return false
            return url.scheme == "https" && url.userInfo == null &&
                (url.port == -1 || url.port == 443) &&
                hosts.any { pattern ->
                    host == pattern || (pattern.startsWith("*.") && host.endsWith(pattern.drop(1)))
                }
        }

        companion object {
            fun read(call: MethodCall): LoginSpec? {
                val title = call.argument<String>("title")?.takeIf { it.length in 1..80 } ?: return null
                val entry = call.argument<String>("entryUrl")?.takeIf { it.length <= 2048 } ?: return null
                val cookies = call.argument<String>("cookieUrl")?.takeIf { it.length <= 2048 } ?: return null
                val hosts = call.argument<List<String>>("navigationHosts")?.takeIf { it.size in 1..16 }
                    ?: return null
                val keys = call.argument<List<String>>("sessionCookies")?.takeIf { it.size in 1..16 }
                    ?: return null
                if (hosts.any { !HOST.matches(it) } || keys.any { it.isEmpty() || it.length > 128 }) {
                    return null
                }
                val spec = LoginSpec(title, entry, cookies, hosts.toSet(), keys.toSet())
                return spec.takeIf { it.allows(Uri.parse(entry)) && it.allows(Uri.parse(cookies)) }
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun showLogin(name: String, spec: LoginSpec, preferredDark: Boolean?, eink: Boolean,
                          result: MethodChannel.Result) {
        val activity = binding?.activity
        if (activity == null) {
            result.error("NO_ACTIVITY", "应用窗口不可用", null)
            return
        }
        pending = result
        val session = ProfileStore.getInstance().getOrCreateProfile(name)
        profile = session
        fun dp(value: Int) = (value * activity.resources.displayMetrics.density).toInt()
        val systemDark = activity.resources.configuration.uiMode and
            Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        val dark = !eink && (preferredDark ?: systemDark)
        val canvas = Color.parseColor(if (eink) "#FFFFFF" else if (dark) "#151517" else "#F6F6F6")
        val ink = Color.parseColor(if (eink) "#000000" else if (dark) "#F5F1EB" else "#262522")
        val layout = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvas)
            fitsSystemWindows = true
        }
        val toolbar = LinearLayout(activity).apply { gravity = Gravity.CENTER_VERTICAL }
        toolbar.addView(Button(activity).apply {
            text = "返回"
            setOnClickListener { finish(null) }
        })
        toolbar.addView(TextView(activity).apply {
            text = spec.title
            textSize = 17f
            setTextColor(ink)
            gravity = Gravity.CENTER
        }, LinearLayout.LayoutParams(0, dp(48), 1f))
        layout.addView(toolbar)
        val hint = TextView(activity).apply {
            text = "登录站点 ${Uri.parse(spec.entryUrl).host}"
            setTextColor(ink)
            setPadding(dp(16), dp(4), dp(16), dp(8))
        }
        layout.addView(hint)
        val progress = ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal)
        layout.addView(progress, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(2)))
        val browser = WebView(activity)
        webView = browser
        WebViewCompat.setProfile(browser, name)
        browser.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            useWideViewPort = true
            loadWithOverviewMode = true
            setSupportZoom(true)
            builtInZoomControls = true
            displayZoomControls = false
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setSupportMultipleWindows(false)
        }
        session.cookieManager.setAcceptThirdPartyCookies(browser, false)
        browser.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.isForMainFrame && !spec.allows(request.url)

            @Deprecated("Used by Android 7 WebView implementations")
            override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean =
                !spec.allows(Uri.parse(url))

            override fun onPageStarted(view: WebView, url: String?, favicon: android.graphics.Bitmap?) {
                if (url == null || !spec.allows(Uri.parse(url))) {
                    view.stopLoading()
                    hint.text = "已阻止未获授权的登录站点"
                } else {
                    hint.text = "登录站点 ${Uri.parse(url).host}"
                    progress.visibility = View.VISIBLE
                }
            }

            override fun onPageFinished(view: WebView, url: String?) {
                progress.visibility = View.GONE
            }

            override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
                handler.cancel()
                progress.visibility = View.GONE
                hint.text = "登录站点安全连接失败"
            }
        }
        layout.addView(browser, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        layout.addView(Button(activity).apply {
            text = "完成登录"
            setOnClickListener {
                val current = browser.url
                if (current == null || !spec.allows(Uri.parse(current))) return@setOnClickListener
                val cookie = session.cookieManager.getCookie(spec.cookieUrl).orEmpty()
                if (cookie.length <= 12 * 1024 && cookie.split(';').any { part ->
                        val key = part.trim().substringBefore('=')
                        key in spec.sessionCookies && part.substringAfter('=', "").isNotEmpty()
                    }) {
                    finish(cookie)
                } else {
                    hint.text = "尚未取得有效登录态，请在网页内完成登录"
                }
            }
        })
        dialog = Dialog(activity, if (dark) android.R.style.Theme_Material_NoActionBar else
            android.R.style.Theme_Material_Light_NoActionBar).apply {
            setContentView(layout)
            setOnCancelListener { finish(null) }
            show()
            window?.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        browser.loadUrl(spec.entryUrl)
    }

    private fun finish(cookie: String?) {
        val result = pending
        pending = null
        dialog?.setOnCancelListener(null)
        dialog?.dismiss()
        dialog = null
        webView?.apply {
            stopLoading()
            (parent as? ViewGroup)?.removeView(this)
            destroy()
        }
        webView = null
        profile?.cookieManager?.flush()
        profile = null
        result?.success(cookie)
    }

    companion object {
        private val PROFILE = Regex("^source_[0-9a-f]{48}$")
        private val HOST = Regex("^(?:\\*\\.)?[a-z0-9.-]{1,253}$")
    }
}
