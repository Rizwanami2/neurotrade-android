package com.example.neurotrade

import java.net.URI

/** URL safety and filename sanitization checks for in-app APK updates. */
object ApkUpdateHelper {
    private val ALLOWED_HOSTS = setOf(
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
        "rizwanami2.github.io"
    )

    fun isAllowedApkUrl(urlStr: String?): Boolean {
        if (urlStr.isNullOrBlank()) return false
        return try {
            val uri = URI(urlStr.trim())
            val scheme = uri.scheme?.lowercase() ?: return false
            val host = uri.host?.lowercase() ?: return false
            scheme == "https" && host in ALLOWED_HOSTS
        } catch (_: Exception) {
            false
        }
    }

    fun sanitizeApkFileName(rawName: String?): String {
        val base = (rawName ?: "NEUROTRADE_update.apk")
            .substringAfterLast('/')
            .substringAfterLast('\\')
        val cleaned = base
            .replace(Regex("[^a-zA-Z0-9._-]"), "_")
            .replace("..", "_")
            .trim('_')
        val nonEmpty = if (cleaned.isEmpty()) "NEUROTRADE_update.apk" else cleaned
        return if (nonEmpty.endsWith(".apk", ignoreCase = true)) nonEmpty else "$nonEmpty.apk"
    }
}
