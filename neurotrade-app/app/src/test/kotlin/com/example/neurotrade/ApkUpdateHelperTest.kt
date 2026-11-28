package com.example.neurotrade

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ApkUpdateHelperTest {
    @Test
    fun allowsExpectedHttpsReleaseHostsAndRejectsUnsafeUrls() {
        assertTrue(ApkUpdateHelper.isAllowedApkUrl("https://github.com/Rizwanami2/neurotrade-android/releases/download/v1.2/NEUROTRADE_v1.2.apk"))
        assertTrue(ApkUpdateHelper.isAllowedApkUrl("https://rizwanami2.github.io/neurotrade-android/NEUROTRADE_v1.2.apk"))
        assertTrue(ApkUpdateHelper.isAllowedApkUrl("https://objects.githubusercontent.com/github-production-release-asset/foo.apk"))
        assertFalse(ApkUpdateHelper.isAllowedApkUrl("http://github.com/Rizwanami2/neurotrade-android/NEUROTRADE.apk"))
        assertFalse(ApkUpdateHelper.isAllowedApkUrl("https://evil.example.com/fake.apk"))
        assertFalse(ApkUpdateHelper.isAllowedApkUrl("javascript:alert(1)"))
        assertFalse(ApkUpdateHelper.isAllowedApkUrl(""))
    }

    @Test
    fun sanitizesApkFileNameSafely() {
        assertEquals("NEUROTRADE_v1.2.apk", ApkUpdateHelper.sanitizeApkFileName("NEUROTRADE_v1.2.apk"))
        assertEquals("foo.apk", ApkUpdateHelper.sanitizeApkFileName("../../foo"))
        assertEquals("NEUROTRADE_update.apk", ApkUpdateHelper.sanitizeApkFileName(null))
    }
}
