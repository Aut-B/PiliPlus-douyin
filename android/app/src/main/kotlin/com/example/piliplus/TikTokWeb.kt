package com.example.piliplus

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 安卓侧 TikTok 取流通道（对标 iOS 的 piliplus/shortvideo_web）。
 *
 * 2026-12-14 用户实测：安卓纯 Dart 抓页面 cookie 为空，TikTok 只回壳页，永远没有
 * playAddr → 看不了也缓存不了。这里给安卓补一条真 WebView 通路：
 *
 * - WebView 自带系统 CookieManager，用户在 WebView 里登录一次，后续请求都带会话；
 * - 页面加载完用 JS 取 __UNIVERSAL_DATA_FOR_REHYDRATION__ / SIGI_STATE
 *   （都是带 id 的结构化 JSON），交给 Dart 侧按条目 id 挑对象取 playAddr；
 * - 不再在整页 HTML 文本里按第一个 playAddr 猜（那会取到推荐流第一条别人的片子）。
 */
object TikTokWeb {
    private const val CHANNEL = "piliplus/tiktok_web"
    private var webView: WebView? = null

    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "resolve" -> resolve(activity, call, result)
                "login" -> login(activity, call, result)
                "cookie" -> {
                    val domain = call.argument<String>("domain") ?: ""
                    // CookieManager.getCookie(url) 只回「对该 URL 生效」的 cookie，
                    // 而 TikTok 的会话是挂在 www.tiktok.com 上的。只查根域
                    // https://tiktok.com 会拿到空串——这正是「安卓已登录却仍显示
                    // 未登录、解析只回壳页」的一个坑。这里把常见主机都问一遍再合并。
                    val hosts = mutableListOf(
                        "https://www.$domain",
                        "https://$domain",
                        "https://m.$domain"
                    )
                    if (domain.contains("tiktok")) {
                        hosts.add("https://www.tiktok.com")
                        hosts.add("https://tiktok.com")
                    }
                    if (domain.contains("douyin")) {
                        hosts.add("https://www.douyin.com")
                        hosts.add("https://douyin.com")
                    }
                    val seen = mutableSetOf<String>()
                    val parts = mutableListOf<String>()
                    val manager = CookieManager.getInstance()
                    for (host in hosts) {
                        val raw = manager.getCookie(host) ?: ""
                        for (pair in raw.split(";")) {
                            val p = pair.trim()
                            if (p.isEmpty()) continue
                            val name = p.substringBefore("=")
                            if (name.isEmpty() || !seen.add(name)) continue
                            parts.add(p)
                        }
                    }
                    result.success(parts.joinToString("; "))
                }
                else -> result.notImplemented()
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun resolve(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val videoId = call.argument<String>("videoId") ?: ""
        val ua = call.argument<String>("userAgent") ?: ""
        if (videoId.isEmpty()) {
            result.error("ARGS", "videoId is required", null)
            return
        }
        activity.runOnUiThread {
            val handler = Handler(Looper.getMainLooper())
            var done = false
            fun finishOnce(payload: String?, error: String?) {
                if (done) return
                done = true
                handler.removeCallbacksAndMessages(null)
                try {
                    webView?.stopLoading()
                } catch (_: Throwable) {
                }
                if (payload != null) {
                    result.success(payload)
                } else {
                    result.error("RESOLVE", error ?: "empty", null)
                }
            }
            try {
                val wv = WebView(activity)
                webView = wv
                wv.settings.javaScriptEnabled = true
                wv.settings.domStorageEnabled = true
                if (ua.isNotEmpty()) wv.settings.userAgentString = ua
                CookieManager.getInstance().setAcceptCookie(true)
                wv.webViewClient = object : WebViewClient() {
                    override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                        CookieManager.getInstance().setAcceptThirdPartyCookies(view, true)
                    }

                    override fun shouldOverrideUrlLoading(
                        view: WebView,
                        request: WebResourceRequest
                    ): Boolean = false

                    override fun onPageFinished(view: WebView, url: String?) {
                        // 页面脚本会继续填充 __UNIVERSAL_DATA...，隔一拍再读一次。
                        handler.postDelayed({
                            view.evaluateJavascript(READ_SCRIPT) { raw ->
                                val text = unquoteJson(raw)
                                if (text.isNotEmpty() && text.contains(videoId)) {
                                    finishOnce(text, null)
                                }
                            }
                        }, 1500)
                    }
                }
                wv.loadUrl("https://www.tiktok.com/@i/video/$videoId")
                handler.postDelayed({ finishOnce(null, "timeout") }, 22000)
            } catch (e: Throwable) {
                finishOnce(null, e.message)
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun login(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val ua = call.argument<String>("userAgent") ?: ""
        activity.runOnUiThread {
            try {
                val wv = WebView(activity)
                webView = wv
                wv.settings.javaScriptEnabled = true
                wv.settings.domStorageEnabled = true
                if (ua.isNotEmpty()) wv.settings.userAgentString = ua
                CookieManager.getInstance().setAcceptCookie(true)
                wv.loadUrl("https://www.tiktok.com/login")
                result.success(true)
            } catch (e: Throwable) {
                result.error("LOGIN", e.message, null)
            }
        }
    }

    private val READ_SCRIPT: String =
        "(function(){try{var s=window.__UNIVERSAL_DATA_FOR_REHYDRATION__;" +
            "if(s){return JSON.stringify(s);}" +
            "var e=document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');" +
            "if(e){return e.textContent||'';}" +
            "var g=window.SIGI_STATE;if(g){return JSON.stringify(g);}" +
            "return '';}catch(err){return '';}})()"

    /** evaluateJavascript 回的是带引号的 JS 字符串字面量，这里还原成原文。 */
    private fun unquoteJson(raw: String?): String {
        if (raw == null || raw == "null") return ""
        var s = raw.trim()
        if (s.length >= 2 && s.startsWith("\"") && s.endsWith("\"")) {
            s = s.substring(1, s.length - 1)
            s = s.replace("\\\"", "\"")
                .replace("\\\\", "\\")
                .replace("\\n", "\n")
                .replace("\\/", "/")
        }
        return s
    }
}