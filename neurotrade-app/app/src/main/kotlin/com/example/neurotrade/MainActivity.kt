package com.example.neurotrade

import android.annotation.SuppressLint
import android.graphics.Color
import android.os.Bundle
import android.view.KeyEvent
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.ComponentActivity
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL

class MainActivity : ComponentActivity() {
    private lateinit var webView: WebView
    private val REMOTE_URL = "https://rizwanami2.github.io/neurotrade-android/neurotrade_mobile.html"
    private val LOCAL_URL = "file:///android_asset/neurotrade_mobile.html"

    class AndroidHttpBridge {
        @JavascriptInterface
        fun request(urlStr: String, method: String, headersJson: String, body: String): String {
            var conn: HttpURLConnection? = null
            return try {
                val url = URL(urlStr)
                conn = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = method.uppercase()
                    connectTimeout = 15000
                    readTimeout = 20000
                    doInput = true
                }
                if (headersJson.isNotBlank()) {
                    val hdrs = JSONObject(headersJson)
                    val keys = hdrs.keys()
                    while (keys.hasNext()) {
                        val k = keys.next()
                        conn.setRequestProperty(k, hdrs.optString(k))
                    }
                }
                if (body.isNotBlank() && method.uppercase() != "GET") {
                    conn.doOutput = true
                    OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(body) }
                }
                val code = conn.responseCode
                val stream = if (code in 200..299) conn.inputStream else (conn.errorStream ?: conn.inputStream)
                val respText = BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { it.readText() }
                JSONObject().apply {
                    put("status", code)
                    put("body", respText)
                }.toString()
            } catch (e: Exception) {
                JSONObject().apply {
                    put("status", 0)
                    put("error", e.message ?: "Native HTTP error")
                }.toString()
            } finally {
                conn?.disconnect()
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.decorView.setBackgroundColor(Color.parseColor("#0B0E14"))
        webView = WebView(this).apply {
            setBackgroundColor(Color.parseColor("#0B0E14"))
        }
        setContentView(webView)

        val s = webView.settings
        s.javaScriptEnabled = true
        s.domStorageEnabled = true
        s.databaseEnabled = true
        s.allowFileAccess = true
        s.allowContentAccess = true
        s.cacheMode = WebSettings.LOAD_NO_CACHE

        webView.addJavascriptInterface(AndroidHttpBridge(), "AndroidHttpBridge")
        webView.webChromeClient = WebChromeClient()

        webView.webViewClient = object : WebViewClient() {
            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?
            ) {
                super.onReceivedError(view, request, error)
                if (request?.isForMainFrame == true) {
                    view?.loadUrl(LOCAL_URL)
                }
            }
        }

        webView.loadUrl("$REMOTE_URL?v=${System.currentTimeMillis()}")
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (keyCode == KeyEvent.KEYCODE_BACK && this::webView.isInitialized && webView.canGoBack()) {
            webView.goBack()
            return true
        }
        return super.onKeyDown(keyCode, event)
    }
}
