package com.reai.recordingcard

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.webkit.CookieManager
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast

/// 在 App 内打开授权页，并在跳到 reai-mobile://callback 时把结果交回登录流程。
/// 系统浏览器处理这个 scheme 时，外脑 App 也注册了同一回调，会弹出选择框，回不到本 App。
class OAuthWebActivity : Activity() {
    private var webView: WebView? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL)
        if (url.isNullOrBlank()) {
            setResult(RESULT_CANCELED)
            finish()
            return
        }

        val view = WebView(this)
        webView = view
        view.setBackgroundColor(Color.WHITE)
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(view, true)
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                return intercept(request.url)
            }

            @Deprecated("Deprecated in Java")
            override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean {
                return intercept(Uri.parse(url))
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                if (request.isForMainFrame && isCallbackUri(request.url)) {
                    completeCallback(request.url)
                }
            }
        }
        setContentView(view)
        view.loadUrl(url)
    }

    override fun onResume() {
        super.onResume()
        webView?.onResume()
    }

    override fun onPause() {
        webView?.onPause()
        super.onPause()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        val view = webView
        if (view != null && view.canGoBack()) {
            view.goBack()
            return
        }
        setResult(RESULT_CANCELED)
        super.onBackPressed()
    }

    override fun onDestroy() {
        webView?.destroy()
        webView = null
        super.onDestroy()
    }

    private fun isCallbackUri(uri: Uri): Boolean =
        uri.scheme == CALLBACK_SCHEME && uri.host == CALLBACK_HOST

    private fun completeCallback(uri: Uri) {
        setResult(RESULT_OK, Intent().setData(uri))
        finish()
    }

    private fun intercept(uri: Uri): Boolean {
        if (isCallbackUri(uri)) {
            completeCallback(uri)
            return true
        }
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme == "http" || scheme == "https") return false

        // 外脑登录页在手机端会通过 weixin://dl/business/?t=... 拉起「外脑AI」小程序；
        // WebView 自身无法处理自定义 scheme，必须交给系统唤起微信并保留当前页等待回跳轮询。
        try {
            val externalIntent = if (scheme == "intent") {
                Intent.parseUri(uri.toString(), Intent.URI_INTENT_SCHEME).apply {
                    addCategory(Intent.CATEGORY_BROWSABLE)
                    component = null
                    selector = null
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            } else {
                Intent(Intent.ACTION_VIEW, uri).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            }
            startActivity(externalIntent)
        } catch (_: ActivityNotFoundException) {
            if (scheme == "weixin" || scheme == "wechat") {
                Toast.makeText(
                    this,
                    "未检测到微信，请使用扫码或验证码登录",
                    Toast.LENGTH_SHORT,
                ).show()
            }
        } catch (_: Throwable) {
            // 忽略异常 scheme，防止 WebView 跳到 ERR_UNKNOWN_URL_SCHEME 错误页。
        }
        return true
    }

    companion object {
        const val EXTRA_URL = "url"
        private const val CALLBACK_SCHEME = "reai-mobile"
        private const val CALLBACK_HOST = "callback"
    }
}
