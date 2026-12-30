package com.fqapp.fqapp

import android.annotation.SuppressLint
import android.app.Dialog
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.net.http.SslError
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.SslErrorHandler
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONTokener
import java.io.ByteArrayInputStream
import java.net.URI
import java.util.concurrent.atomic.AtomicReference

internal fun sharesWebViewOrigin(initial: String, target: String): Boolean {
    fun origin(url: String): Triple<String, String, Int>? {
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return null
        val host = uri.host?.lowercase() ?: return null
        val port = if (uri.port != -1) uri.port else if (scheme == "https") 443 else 80
        return Triple(scheme, host, port)
    }
    val first = origin(initial) ?: return false
    return first == origin(target)
}

internal class LegadoWebViewMatch(
    private val pattern: Regex?,
    private val matchNavigation: Boolean,
    private val initialUrl: String,
) {
    private val matched = AtomicReference<String?>(null)
    val url: String get() = matched.get().orEmpty()
    val waitingForMatch: Boolean get() = pattern != null && matched.get() == null

    fun accept(url: String, navigation: Boolean): Boolean {
        if (pattern == null || navigation != matchNavigation || matched.get() != null) return false
        if (navigation && url == initialUrl) return false
        if (!url.startsWith("https://") && !url.startsWith("http://")) return false
        return pattern.matches(url) && matched.compareAndSet(null, url)
    }
}

internal class LegadoWebViewTiming(
    private val timeoutMs: Long?,
    private val now: () -> Long = { SystemClock.elapsedRealtime() },
) {
    private val started = now()
    val active: Boolean get() = timeoutMs == null || now() - started < timeoutMs

    companion object {
        // BackstageWebView adds a short settling delay. Only a plain DOM
        // capture needs the extra 900ms when the source supplies no delay.
        fun initialDelay(configured: Long, hasJs: Boolean): Long =
            100L + (configured.coerceIn(0L, 30_000L).takeIf { it > 0 } ?: if (hasJs) 0L else 900L)

        // Android returns JSON, so "" and "null" (quoted) are actual values.
        fun needsResult(raw: String?): Boolean =
            raw.isNullOrEmpty() || raw == "null" || raw == "undefined"

        fun retryDelay(retry: Int): Long? =
            if (retry > 30) null else (retry + 1).coerceAtMost(5) * 200L
    }
}

/**
 * Visible interactive Android WebView host for Legado JSON book sources.
 *
 * Security & isolation invariants:
 * - Never calls `CookieManager.removeAllCookies()` or `WebStorage.deleteAllData()`,
 *   preserving the host app's real Fanqie account login state untouched.
 * - Strictly blocks reading, writing, or expiring cookies for Fanqie / Bytedance
 *   domains (`isProtectedHost`).
 * - Never automates, clicks through, or bypasses CAPTCHA / Cloudflare challenges:
 *   shows the real browser page so the human user can complete verification and
 *   tap "完成验证，提取当前页面".
 */
class LegadoWebViewPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private var binding: ActivityPluginBinding? = null
    private var dialog: Dialog? = null
    private var webView: WebView? = null
    private var pending: MethodChannel.Result? = null
    private var activeRequestId: Long? = null
    private val handler = Handler(Looper.getMainLooper())
    private var autoCaptureRunnable: Runnable? = null
    private var clearInjectedCookies: (() -> Unit)? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "fqapp/legado_webview")
        channel.setMethodCallHandler(this)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        finishCancelled()
        binding = null
    }

    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        finishCancelled()
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "defaultUserAgent" -> result.success(binding?.activity?.let { WebSettings.getDefaultUserAgent(it) })
            "fetch" -> startFetch(call, result)
            "cancel" -> {
                if (activeRequestId == call.argument<Number>("requestId")?.toLong()) {
                    finishCancelled()
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun startFetch(call: MethodCall, result: MethodChannel.Result) {
        val activity = binding?.activity
        if (activity == null) {
            result.error("NO_ACTIVITY", "应用窗口不可用，无法打开 WebView", null)
            return
        }
        if (pending != null) {
            result.error("BUSY", "另一个 Legado WebView 抓取窗口正在运行", null)
            return
        }

        val url = call.argument<String>("url").orEmpty().trim()
        val html = call.argument<String>("html").orEmpty()
        val method = call.argument<String>("method").orEmpty().uppercase().ifEmpty { "GET" }
        val loadHtml = call.argument<Boolean>("loadHtml") == true || html.isNotEmpty()
        val matchNavigation = call.argument<Boolean>("matchNavigation") == true
        val allowCookies = call.argument<Boolean>("allowCookies") == true
        val js = call.argument<String>("js").orEmpty().trim()
        val sourceRegexStr = call.argument<String>("sourceRegex").orEmpty().trim()
        val delayMs = LegadoWebViewTiming.initialDelay(
            call.argument<Number>("webViewDelayTime")?.toLong() ?: 0L,
            js.isNotEmpty(),
        )
        val timing = LegadoWebViewTiming(call.argument<Number>("timeoutMs")?.toLong())
        val titleText = call.argument<String>("title").orEmpty().ifEmpty { "Legado WebView 抓取" }
        val initialCookie = call.argument<String>("initialCookie").orEmpty().trim()
        val interactive = call.argument<Boolean>("interactive") == true
        val rawHeaders = call.argument<Map<*, *>>("headers").orEmpty()
        val headers = mutableMapOf<String, String>()
        for ((k, v) in rawHeaders) {
            if (k != null && v != null) {
                headers[k.toString()] = v.toString()
            }
        }

        if (url.isEmpty() && html.isEmpty()) {
            result.error("BAD_ARGUMENT", "url 与 html 不能同时为空", null)
            return
        }
        if (isProtectedHost(url) || (method == "POST" && !loadHtml)) {
            result.error("BAD_ARGUMENT", "书源网页地址受保护或缺少已提交的表单响应", null)
            return
        }

        val sourceRegex = try {
            sourceRegexStr.takeIf { it.isNotEmpty() }?.let { Regex(it) }
        } catch (_: IllegalArgumentException) {
            result.error("BAD_ARGUMENT", "书源资源地址正则表达式无效", null)
            return
        }

        pending = result
        activeRequestId = call.argument<Number>("requestId")?.toLong()
        val matched = LegadoWebViewMatch(sourceRegex, matchNavigation, url)
        var mainStatus = 0
        var captured = false
        var pageNumber = 0L
        var readyPage = -1L
        var startedUrl: String? = null

        // Inject ONLY this source's isolated cookies for this specific non-protected URL.
        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        val injectedCookieNames = mutableSetOf<String>()
        clearInjectedCookies = {
            if (injectedCookieNames.isNotEmpty()) {
                expireCookiesForNonProtectedUrl(url, "", injectedCookieNames)
            }
        }
        if (allowCookies && url.isNotEmpty() && !isProtectedHost(url) && initialCookie.isNotEmpty()) {
            for (part in initialCookie.split(";")) {
                val trimmed = part.trim()
                val eq = trimmed.indexOf('=')
                if (eq > 0) {
                    val name = trimmed.substring(0, eq).trim()
                    if (name.isNotEmpty()) {
                        injectedCookieNames.add(name)
                        cookieManager.setCookie(url, "$trimmed; Path=/")
                    }
                }
            }
            cookieManager.flush()
        }

        fun dp(value: Int) = (value * activity.resources.displayMetrics.density).toInt()
        val dark = activity.resources.configuration.uiMode and
            android.content.res.Configuration.UI_MODE_NIGHT_MASK ==
            android.content.res.Configuration.UI_MODE_NIGHT_YES
        val canvas = Color.parseColor(if (dark) "#151517" else "#F6F6F6")
        val ink = Color.parseColor(if (dark) "#F5F1EB" else "#262522")
        val muted = Color.parseColor(if (dark) "#A7A39E" else "#706C66")
        val accent = Color.parseColor("#1D6F5F")

        val layout = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvas)
            fitsSystemWindows = true
        }

        val toolbar = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8), dp(4), dp(8), dp(4))
        }

        fun textButton(label: String, action: () -> Unit) = Button(activity).apply {
            text = label
            isAllCaps = false
            setTextColor(ink)
            textSize = 13f
            setBackgroundColor(Color.TRANSPARENT)
            minWidth = dp(48)
            minimumHeight = dp(44)
            setOnClickListener { action() }
        }

        val hint = TextView(activity).apply {
            text = if (interactive) {
                "正在真实浏览器中打开页面；如遇 Cloudflare / 人机验证，请直接操作完成后点击下方按钮。"
            } else {
                "正在真实 WebView 中渲染页面；如遇人机验证请直接操作，完成后点击下方「提取当前页面」。"
            }
            setTextColor(muted)
            textSize = 12f
            setPadding(dp(16), dp(2), dp(16), dp(8))
        }

        val progress = ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal).apply {
            isIndeterminate = true
        }

        fun isCurrent(browser: WebView, page: Long) =
            pending === result && webView === browser && page == pageNumber && timing.active

        fun schedule(browser: WebView, page: Long, delay: Long, action: () -> Unit) {
            autoCaptureRunnable?.let { handler.removeCallbacks(it) }
            val task = Runnable {
                if (isCurrent(browser, page)) action()
            }
            autoCaptureRunnable = task
            handler.postDelayed(task, delay)
        }

        fun captureAndFinish(browser: WebView, manual: Boolean = false) {
            val page = pageNumber
            if (captured || !isCurrent(browser, page) || (!manual && matched.waitingForMatch)) return
            captured = true
            autoCaptureRunnable?.let { handler.removeCallbacks(it) }
            autoCaptureRunnable = null

            val finalUrl = browser.url?.takeUnless { it.isEmpty() || (loadHtml && it == "about:blank") } ?: url
            browser.evaluateJavascript("(function(){return document.documentElement ? document.documentElement.outerHTML : '';})()") { rawHtml ->
                if (!isCurrent(browser, page)) return@evaluateJavascript
                val decodedHtml = decodeJsString(rawHtml)
                fun finish(jsResult: String) {
                    completeWithPayload(
                        finalUrl = finalUrl,
                        sourceUrl = if (allowCookies) url else "",
                        html = decodedHtml,
                        jsResult = jsResult,
                        overrideUrl = matched.url,
                        statusCode = mainStatus,
                        injectedNames = injectedCookieNames,
                    )
                }
                if (js.isEmpty() || sourceRegex != null) {
                    finish("")
                    return@evaluateJavascript
                }
                // Only the ordinary evaluator polls. Re-running a resource
                // trigger or a user's explicit extraction can repeat actions.
                fun evaluate(retry: Int) {
                    browser.evaluateJavascript(js) jsCallback@{ rawJs ->
                        if (!isCurrent(browser, page)) return@jsCallback
                        if (manual || !LegadoWebViewTiming.needsResult(rawJs)) {
                            finish(decodeJsString(rawJs))
                            return@jsCallback
                        }
                        val wait = LegadoWebViewTiming.retryDelay(retry)
                        if (wait == null) {
                            finishError("JS_TIMEOUT", "WebView 脚本执行超时")
                        } else {
                            schedule(browser, page, wait) { evaluate(retry + 1) }
                        }
                    }
                }
                evaluate(0)
            }
        }

        fun onMatch(browser: WebView) {
            // Resource interception runs on a worker thread. Wait for the
            // main frame's normal page check before automatic extraction.
            handler.post {
                if (readyPage == pageNumber) captureAndFinish(browser)
            }
        }

        val browser = WebView(activity).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.useWideViewPort = true
            settings.loadWithOverviewMode = true
            settings.setSupportZoom(true)
            settings.builtInZoomControls = true
            settings.displayZoomControls = false
            settings.allowFileAccess = false
            settings.allowContentAccess = false
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            settings.cacheMode = WebSettings.LOAD_DEFAULT
            val customUa = headers.entries.firstOrNull { it.key.equals("User-Agent", true) }?.value
            if (!customUa.isNullOrBlank()) {
                settings.userAgentString = customUa
            } else {
                settings.userAgentString =
                    "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"
            }

            webViewClient = object : WebViewClient() {
                override fun shouldInterceptRequest(
                    view: WebView,
                    request: WebResourceRequest,
                ): WebResourceResponse? {
                    val reqUrl = request.url?.toString().orEmpty()
                    if (isProtectedHost(reqUrl)) {
                        return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
                    }
                    if (!request.isForMainFrame && matched.accept(reqUrl, navigation = false)) onMatch(view)
                    return super.shouldInterceptRequest(view, request)
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView,
                    request: WebResourceRequest,
                ): Boolean {
                    val reqUrl = request.url?.toString().orEmpty()
                    if (isProtectedHost(reqUrl)) return true
                    if (request.isForMainFrame && matched.accept(reqUrl, navigation = true)) {
                        onMatch(view)
                        return true
                    }
                    return !(reqUrl.startsWith("http://") || reqUrl.startsWith("https://"))
                }

                override fun onPageStarted(view: WebView, pageUrl: String?, favicon: Bitmap?) {
                    if (pending !== result || webView !== view) return
                    // A redirect can start while DOM or JS evaluation is in flight.
                    pageNumber++
                    startedUrl = pageUrl
                    captured = false
                    mainStatus = 0
                    progress.visibility = View.VISIBLE
                    autoCaptureRunnable?.let { handler.removeCallbacks(it) }
                }

                override fun onReceivedHttpError(
                    view: WebView,
                    request: WebResourceRequest,
                    errorResponse: WebResourceResponse,
                ) {
                    if (request.isForMainFrame) mainStatus = errorResponse.statusCode
                }

                override fun onPageFinished(view: WebView, pageUrl: String?) {
                    if (captured || pending !== result || webView !== view) return
                    // A dynamic page may change its URL via history.replaceState.
                    if (pageUrl != null && pageUrl != startedUrl && pageUrl != view.url) return
                    val page = pageNumber
                    progress.visibility = View.GONE
                    CookieManager.getInstance().flush()

                    // Check if the rendered page is a human/Cloudflare challenge interstitial.
                    // Never attempt to bypass or click challenges — keep visible UI open for user!
                    view.evaluateJavascript(
                        "(function(){return JSON.stringify({t: document.title || '', b: (document.body && document.body.innerText ? document.body.innerText.slice(0, 600) : ''), h: (document.documentElement ? document.documentElement.outerHTML.slice(0, 1500) : '')});})()"
                    ) { infoRaw ->
                        if (captured || !isCurrent(view, page) || readyPage == page) return@evaluateJavascript
                        val infoText = decodeJsString(infoRaw)
                        val isChallenge = looksLikeChallengePage(infoText)
                        if (isChallenge) {
                            hint.text = "检测到站点安全/人机验证，请在下方直接完成验证，通过后点击「完成验证，提取当前页面」。"
                        } else if (!interactive) {
                            readyPage = page
                            when {
                                sourceRegex == null -> schedule(view, page, delayMs) { captureAndFinish(view) }
                                !matched.waitingForMatch -> captureAndFinish(view)
                                js.isNotEmpty() -> schedule(view, page, delayMs) {
                                    if (matched.waitingForMatch) view.evaluateJavascript(js, null)
                                }
                            }
                        } else {
                            hint.text = "页面已加载完成（${pageUrl.orEmpty()}），确认内容后可点击「完成验证，提取当前页面」。"
                        }
                    }
                }

                override fun onReceivedSslError(
                    view: WebView,
                    handler: SslErrorHandler,
                    error: SslError,
                ) {
                    handler.cancel()
                    progress.visibility = View.GONE
                    hint.text = "站点 SSL 证书校验失败，请取消或更换书源。"
                }
            }
        }
        cookieManager.setAcceptThirdPartyCookies(browser, false)
        webView = browser

        toolbar.addView(textButton("取消") { finishCancelled() })
        toolbar.addView(
            TextView(activity).apply {
                text = titleText
                textSize = 16f
                setTextColor(ink)
                setTypeface(typeface, Typeface.BOLD)
                gravity = Gravity.CENTER
                maxLines = 1
            },
            LinearLayout.LayoutParams(0, dp(44), 1f),
        )
        toolbar.addView(textButton("刷新") { browser.reload() })
        layout.addView(toolbar)
        layout.addView(hint)
        layout.addView(
            progress,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(2)),
        )
        layout.addView(
            browser,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f),
        )

        val footer = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(8), dp(16), dp(12))
        }
        footer.addView(
            Button(activity).apply {
                text = "完成验证，提取当前页面"
                isAllCaps = false
                textSize = 15f
                setTextColor(Color.WHITE)
                minimumHeight = dp(48)
                background = GradientDrawable().apply {
                    setColor(accent)
                    cornerRadius = dp(12).toFloat()
                }
                setOnClickListener { captureAndFinish(browser, manual = true) }
            },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT),
        )
        layout.addView(footer)

        val dlg = Dialog(activity, android.R.style.Theme_DeviceDefault_NoActionBar_Fullscreen).apply {
            setContentView(layout)
            setCancelable(true)
            setOnCancelListener { finishCancelled() }
            window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        dialog = dlg
        dlg.show()

        if (loadHtml) {
            browser.loadDataWithBaseURL(
                url.ifEmpty { "about:blank" },
                html,
                "text/html",
                "UTF-8",
                null,
            )
        } else {
            val extraHeaders = headers.filterKeys { !it.equals("User-Agent", true) }
            if (extraHeaders.isEmpty()) {
                browser.loadUrl(url)
            } else {
                browser.loadUrl(url, extraHeaders)
            }
        }
    }

    private fun completeWithPayload(
        finalUrl: String,
        sourceUrl: String,
        html: String,
        jsResult: String,
        overrideUrl: String,
        statusCode: Int,
        injectedNames: Set<String>,
    ) {
        val cookieManager = CookieManager.getInstance()
        cookieManager.flush()
        // CookieManager is shared across Android WebViews. Never read or
        // expire cookies from another origin reached while rendering.
        val sameOrigin = sharesWebViewOrigin(sourceUrl, finalUrl) && !isProtectedHost(finalUrl)
        val capturedCookie = if (sameOrigin) {
            cookieManager.getCookie(finalUrl).orEmpty()
        } else {
            ""
        }
        if (sameOrigin) expireCookiesForNonProtectedUrl(finalUrl, capturedCookie, injectedNames)
        if (sourceUrl.isNotEmpty() && sourceUrl != finalUrl) {
            expireCookiesForNonProtectedUrl(sourceUrl, capturedCookie, injectedNames)
        }

        val payload = hashMapOf<String, Any>(
            "url" to finalUrl,
            "html" to html,
            "cookie" to capturedCookie,
            "jsResult" to jsResult,
            "overrideUrl" to overrideUrl,
            "statusCode" to statusCode,
        )
        val callback = pending
        pending = null
        clearInjectedCookies = null
        cleanupUi()
        callback?.success(payload)
    }

    private fun expireCookiesForNonProtectedUrl(
        targetUrl: String,
        cookieHeader: String,
        extraNames: Set<String>,
    ) {
        if (targetUrl.isEmpty() || isProtectedHost(targetUrl)) return
        val cm = CookieManager.getInstance()
        val names = mutableSetOf<String>()
        names.addAll(extraNames)
        for (part in cookieHeader.split(";")) {
            val eq = part.indexOf('=')
            if (eq > 0) {
                val n = part.substring(0, eq).trim()
                if (n.isNotEmpty()) names.add(n)
            }
        }
        for (n in names) {
            cm.setCookie(targetUrl, "$n=; Max-Age=0; Path=/")
        }
        cm.flush()
    }

    private fun finishCancelled() = finishError("CANCELLED", "用户取消了 WebView 抓取")

    private fun finishError(code: String, message: String) {
        val callback = pending
        pending = null
        clearInjectedCookies?.invoke()
        clearInjectedCookies = null
        cleanupUi()
        callback?.error(code, message, null)
    }

    private fun cleanupUi() {
        activeRequestId = null
        autoCaptureRunnable?.let { handler.removeCallbacks(it) }
        autoCaptureRunnable = null
        webView?.apply {
            stopLoading()
            webViewClient = WebViewClient()
            (parent as? ViewGroup)?.removeView(this)
            removeAllViews()
            destroy()
        }
        webView = null
        dialog?.dismiss()
        dialog = null
    }

    private fun decodeJsString(raw: String?): String {
        if (raw == null || raw == "null" || raw == "undefined") return ""
        return runCatching {
            val parsed = JSONTokener(raw).nextValue()
            if (parsed == null || parsed == org.json.JSONObject.NULL) "" else parsed.toString()
        }.getOrDefault(raw)
    }

    private fun looksLikeChallengePage(text: String): Boolean {
        val low = text.lowercase()
        return low.contains("just a moment") ||
            low.contains("cf-browser-verification") ||
            low.contains("challenge-platform") ||
            low.contains("challenges.cloudflare.com") ||
            low.contains("cf-turnstile") ||
            low.contains("hcaptcha") ||
            low.contains("recaptcha") ||
            low.contains("verify you are human") ||
            low.contains("checking your browser") ||
            text.contains("人机验证") ||
            text.contains("确认您是真人") ||
            text.contains("安全验证")
    }

    private fun isProtectedHost(rawUrl: String): Boolean {
        val host = runCatching { Uri.parse(rawUrl).host.orEmpty().lowercase().trimEnd('.') }.getOrDefault("")
        if (host.isEmpty()) return false
        return PROTECTED_HOSTS.any { host == it || host.endsWith(".$it") }
    }

    companion object {
        private val PROTECTED_HOSTS = listOf(
            "fanqienovel.com",
            "fqnovel.com",
            "snssdk.com",
            "bytedance.com",
            "toutiao.com",
            "douyin.com",
        )
    }
}
