package com.fqapp.fqapp

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.net.http.SslError
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.SslErrorHandler
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView

internal val SOURCE_LOGIN_PROFILE = Regex("^source_[0-9a-f]{48}$")

internal data class SourceLoginSpec(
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

    fun completedSession(cookie: String?): String? = cookie?.takeIf {
        it.length <= 12 * 1024 && it.split(';').any { part ->
            part.trim().substringBefore('=') in sessionCookies &&
                part.substringAfter('=', "").isNotEmpty()
        }
    }

    fun writeTo(bundle: Bundle) {
        bundle.putString("title", title)
        bundle.putString("entryUrl", entryUrl)
        bundle.putString("cookieUrl", cookieUrl)
        bundle.putStringArrayList("navigationHosts", ArrayList(hosts))
        bundle.putStringArrayList("sessionCookies", ArrayList(sessionCookies))
    }

    companion object {
        private val HOST = Regex("^(?:\\*\\.)?[a-z0-9.-]{1,253}$")

        fun read(
            title: String?, entry: String?, cookie: String?,
            hosts: List<String>?, keys: List<String>?,
        ): SourceLoginSpec? {
            if (title == null || title.length !in 1..80 ||
                entry == null || entry.length > 2048 || cookie == null || cookie.length > 2048 ||
                hosts == null || hosts.size !in 1..16 || keys == null || keys.size !in 1..16 ||
                hosts.any { !HOST.matches(it) } || keys.any { it.isEmpty() || it.length > 128 }
            ) return null
            val spec = SourceLoginSpec(title, entry, cookie, hosts.toSet(), keys.toSet())
            return spec.takeIf { it.allows(Uri.parse(entry)) && it.allows(Uri.parse(cookie)) }
        }
    }
}

internal fun clearSourceLoginSession(cookies: CookieManager, storage: WebStorage, done: (Boolean) -> Unit) {
    cookies.removeAllCookies {
        val cleared = runCatching {
            cookies.flush()
            storage.deleteAllData()
        }.isSuccess
        done(cleared)
    }
}

internal class SourceLoginDialog(
    private val activity: Activity,
    private val spec: SourceLoginSpec,
    private val preferredDark: Boolean?,
    private val eink: Boolean,
    private val cookies: CookieManager,
    private val configureBrowser: (WebView) -> Unit = {},
    private val finish: (String?) -> Unit,
) {
    private var dialog: Dialog? = null
    private var webView: WebView? = null

    @SuppressLint("SetJavaScriptEnabled")
    fun show() {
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
        configureBrowser(browser)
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
        cookies.setAcceptThirdPartyCookies(browser, false)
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
                val cookie = spec.completedSession(cookies.getCookie(spec.cookieUrl))
                if (cookie != null) {
                    finish(cookie)
                } else {
                    hint.text = "尚未取得有效登录态，请在网页内完成登录"
                }
            }
        })
        val loginDialog = Dialog(activity, if (dark) android.R.style.Theme_Material_NoActionBar else
            android.R.style.Theme_Material_Light_NoActionBar)
        dialog = loginDialog
        loginDialog.apply {
            setContentView(layout)
            setOnCancelListener { finish(null) }
            show()
            window?.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        browser.loadUrl(spec.entryUrl)
    }

    fun dismiss() {
        dialog?.setOnCancelListener(null)
        dialog?.dismiss()
        dialog = null
        webView?.apply {
            stopLoading()
            (parent as? ViewGroup)?.removeView(this)
            destroy()
        }
        webView = null
        cookies.flush()
    }
}
