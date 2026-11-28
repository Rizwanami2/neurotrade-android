package com.example.neurotrade

import android.annotation.SuppressLint
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.KeyEvent
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.ComponentActivity
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL

class MainActivity : ComponentActivity() {
    private lateinit var webView: WebView
    private val REMOTE_URL = "https://rizwanami2.github.io/neurotrade-android/neurotrade_mobile.html"
    private val LOCAL_URL = "file:///android_asset/neurotrade_mobile.html"

    private var pendingInstallApk: File? = null
    @Volatile private var isApkDownloadInFlight = false

    inner class AndroidHttpBridge {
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
                val stream = if (code in 200..299) conn.inputStream else conn.errorStream
                val respText = stream?.let { BufferedReader(InputStreamReader(it, Charsets.UTF_8)).use { r -> r.readText() } } ?: ""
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

        @JavascriptInterface
        fun getAppVersionCode(): Int {
            return try {
                val info = packageManager.getPackageInfo(packageName, 0)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    info.longVersionCode.toInt()
                } else {
                    @Suppress("DEPRECATION")
                    info.versionCode
                }
            } catch (_: Exception) {
                1
            }
        }

        @JavascriptInterface
        fun getAppVersionName(): String {
            return try {
                packageManager.getPackageInfo(packageName, 0).versionName ?: "1.2"
            } catch (_: Exception) {
                "1.2"
            }
        }

        @JavascriptInterface
        fun downloadAndInstallApk(apkUrl: String, fileName: String?): String {
            return startApkDownloadAndInstall(apkUrl, ApkUpdateHelper.sanitizeApkFileName(fileName))
        }

        @JavascriptInterface
        fun openExternalUrl(url: String): Boolean {
            return openExternalUri(url)
        }
    }

    private fun openExternalUri(urlStr: String): Boolean {
        return try {
            val intent = if (urlStr.startsWith("intent://")) {
                Intent.parseUri(urlStr, Intent.URI_INTENT_SCHEME)
            } else {
                Intent(Intent.ACTION_VIEW, Uri.parse(urlStr))
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun dispatchApkProgress(status: String, percent: Int, message: String) {
        val payload = JSONObject().apply {
            put("status", status)
            put("percent", percent)
            put("message", message)
        }.toString()
        runOnUiThread {
            if (this::webView.isInitialized) {
                webView.evaluateJavascript("window.onNativeApkProgress && window.onNativeApkProgress($payload);", null)
            }
        }
    }

    private fun openHttpFollowingRedirects(startUrl: String): HttpURLConnection {
        var current = startUrl
        for (hop in 0..6) {
            if (!ApkUpdateHelper.isAllowedApkUrl(current)) {
                throw SecurityException("Blocked redirect host: $current")
            }
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                instanceFollowRedirects = false
                connectTimeout = 20000
                readTimeout = 30000
                setRequestProperty("User-Agent", "NEUROTRADE-Android-Updater")
            }
            val code = conn.responseCode
            if (code in listOf(301, 302, 303, 307, 308)) {
                val loc = conn.getHeaderField("Location") ?: ""
                conn.disconnect()
                if (loc.isBlank()) throw IllegalStateException("Empty redirect Location")
                current = URL(URL(current), loc).toString()
                continue
            }
            return conn
        }
        throw IllegalStateException("Too many redirects while downloading APK")
    }

    private fun startApkDownloadAndInstall(apkUrl: String, fileName: String): String {
        if (!ApkUpdateHelper.isAllowedApkUrl(apkUrl)) {
            val err = "Invalid APK URL host"
            dispatchApkProgress("error", 0, err)
            return JSONObject().put("started", false).put("error", err).toString()
        }
        if (isApkDownloadInFlight) {
            return JSONObject().put("started", false).put("error", "APK download already in progress").toString()
        }

        isApkDownloadInFlight = true
        dispatchApkProgress("downloading", 1, "Connecting to release server...")

        Thread {
            var conn: HttpURLConnection? = null
            val apkDir = File(cacheDir, "apk_updates").apply { mkdirs() }
            val partFile = File(apkDir, "$fileName.part")
            val finalFile = File(apkDir, fileName)
            try {
                conn = openHttpFollowingRedirects(apkUrl)
                val code = conn.responseCode
                if (code !in 200..299) {
                    throw IllegalStateException("HTTP $code from release host")
                }
                val total = conn.contentLengthLong
                var downloaded = 0L
                var lastPct = -1
                var lastEmitMs = 0L

                if (partFile.exists()) partFile.delete()
                conn.inputStream.use { input ->
                    FileOutputStream(partFile).use { output ->
                        val buf = ByteArray(16 * 1024)
                        while (true) {
                            val read = input.read(buf)
                            if (read < 0) break
                            output.write(buf, 0, read)
                            downloaded += read
                            val now = System.currentTimeMillis()
                            val pct = if (total > 0L) ((downloaded * 100L) / total).toInt().coerceIn(1, 99) else 50
                            if (pct != lastPct && (pct - lastPct >= 2 || now - lastEmitMs > 300L)) {
                                lastPct = pct
                                lastEmitMs = now
                                val mbDone = String.format("%.2f", downloaded / (1024.0 * 1024.0))
                                val mbTot = if (total > 0L) String.format("%.2f MB", total / (1024.0 * 1024.0)) else "..."
                                dispatchApkProgress("downloading", pct, "Downloading $mbDone / $mbTot ($pct%)")
                            }
                        }
                        output.flush()
                    }
                }

                // Verify APK ZIP magic header ('PK') & non-trivial size so HTML errors never launch installer
                if (partFile.length() < 500_000L) {
                    throw IllegalStateException("Downloaded APK too small (${partFile.length()} bytes)")
                }
                val magic = ByteArray(2)
                partFile.inputStream().use { it.read(magic) }
                if (magic[0] != 0x50.toByte() || magic[1] != 0x4B.toByte()) {
                    throw IllegalStateException("Invalid APK package signature bytes")
                }

                apkDir.listFiles()?.forEach { f ->
                    if (f != partFile && f.name.endsWith(".apk")) f.delete()
                }
                if (finalFile.exists()) finalFile.delete()
                if (!partFile.renameTo(finalFile)) {
                    partFile.copyTo(finalFile, overwrite = true)
                    partFile.delete()
                }

                runOnUiThread { promptApkInstall(finalFile) }
            } catch (e: Exception) {
                if (partFile.exists()) partFile.delete()
                dispatchApkProgress("error", 0, e.message ?: "APK download failed")
            } finally {
                conn?.disconnect()
                isApkDownloadInFlight = false
            }
        }.start()

        return JSONObject().put("started", true).toString()
    }

    private fun promptApkInstall(apkFile: File) {
        if (!apkFile.exists()) {
            dispatchApkProgress("error", 0, "Downloaded APK file missing")
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
            pendingInstallApk = apkFile
            dispatchApkProgress("permission", 100, "Enable 'Allow from this source' in Settings, then navigate Back.")
            val permIntent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(permIntent)
            return
        }

        val apkUri = FileProvider.getUriForFile(this, "$packageName.fileprovider", apkFile)
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        dispatchApkProgress("ready", 100, "Android installer opened — tap Update!")
        startActivity(installIntent)
    }

    override fun onResume() {
        super.onResume()
        val queued = pendingInstallApk
        if (queued != null && queued.exists() && (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls())) {
            pendingInstallApk = null
            promptApkInstall(queued)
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

        webView.setDownloadListener { url, _, _, mimeType, _ ->
            if (!url.isNullOrBlank() && (url.endsWith(".apk", ignoreCase = true) || mimeType == "application/vnd.android.package-archive")) {
                startApkDownloadAndInstall(url, ApkUpdateHelper.sanitizeApkFileName(url.substringAfterLast('/')))
            } else if (!url.isNullOrBlank()) {
                openExternalUri(url)
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                if (request?.isForMainFrame != true) return false
                val targetUrl = request.url?.toString() ?: return false
                if (targetUrl.endsWith(".apk", ignoreCase = true)) {
                    startApkDownloadAndInstall(targetUrl, ApkUpdateHelper.sanitizeApkFileName(targetUrl.substringAfterLast('/')))
                    return true
                }
                if (targetUrl.startsWith("https://rizwanami2.github.io/neurotrade-android/") || targetUrl.startsWith("file:///android_asset/")) {
                    return false
                }
                return openExternalUri(targetUrl)
            }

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
