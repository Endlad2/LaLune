// SPDX-License-Identifier: Apache-2.0
//
// Device ID передаётся только ядру CSQTT 2.1.9.

package com.lalune.lalune

import android.content.Context
import android.util.Log
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.regex.Pattern

class CoreManager(private val context: Context) {

    companion object {
        private const val TAG = "LaLune-Core"

        @Volatile private var activeCore: Process? = null

        /**
         * Kills core processes of THIS app that nobody manages any more (left by a
         * previous Backend instance). Matches by the native library directory, so
         * it never touches other apps; same UID, so killProcess is allowed.
         */
        fun killStaleCores(context: Context) {
            val libDir = context.applicationInfo.nativeLibraryDir
            val me = android.os.Process.myPid()
            val killed = ArrayList<Int>()
            try {
                File("/proc").listFiles()?.forEach { dir ->
                    val pid = dir.name.toIntOrNull() ?: return@forEach
                    if (pid == me) return@forEach
                    val cmd = try {
                        File(dir, "cmdline").readBytes().toString(Charsets.ISO_8859_1)
                    } catch (_: Exception) { return@forEach }
                    if (cmd.startsWith(libDir)) {
                        android.os.Process.killProcess(pid)
                        killed.add(pid)
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "[CORE] killStaleCores: ${e.message}")
            }
            if (killed.isNotEmpty()) Log.w(TAG, "[CORE] killed stale core process(es): $killed")
        }

        const val PROTO_CSQTT = "CSQTT"
        const val PROTO_CSQTT_219 = "CSQTT 2.1.9"
        const val PROTO_CSQTT_251 = "CSQTT 2.5.1"
        const val PROTO_CSQTTR = "CSQTTR"
        const val PROTO_ROVS = "RoVS"
        const val ROVS_RELEASE = "2026.12.24.13.50.49"
        const val CSQTT_RELEASE = "2026.12.24.14.05"
        const val CSQTTR_RELEASE = "2026.12.24.15.07"

        fun effectiveSettings(settings: org.json.JSONObject, protocol: String): org.json.JSONObject {
            if (!protocol.equals(PROTO_ROVS, ignoreCase = true)) return settings
            val result = org.json.JSONObject(settings.toString())
            val nested = settings.optJSONObject("rovsSettings") ?: org.json.JSONObject()
            val defaults = org.json.JSONObject("""{"workers":10,"autoApiWorkers":10,"authMode":"manual","vkHashes":"","externalHashesUrl":"","obfs":"video","fingerprint":"firefox","clientIds":"8202606,6287487","captchaMode":"auto","vkAuthMode":"vkcalls","turnTransport":"udp","turnHost":"","turnPort":"","showCoreLogs":false,"shareVpn":false,"enableSmartTunnel":false,"ipRoutingMode":"blacklist","ipRoutingIps":"","androidAppRoutingMode":"blacklist","androidVpnApps":[],"androidAutoSleepTunnel":true}""")
            for (key in listOf("peer", "password", "vkHashes", "workers", "autoWorkers", "autoApiWorkers", "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds", "captchaMode", "vkAuthMode", "turnTransport", "turnHost", "turnPort", "validateVkHashes", "allowHashRedistribution", "enableSmartTunnel", "showCoreLogs", "shareVpn", "desktopSocks5Mode", "ipRoutingMode", "ipRoutingIps", "androidAppRoutingMode", "androidVpnApps", "androidAutoSleepTunnel")) {
                result.remove(key)
                if (nested.has(key)) result.put(key, nested.get(key))
                else if (defaults.has(key)) result.put(key, defaults.get(key))
            }
            result.put("workers", result.optInt("workers", 10).coerceIn(5, 100))
            result.put("autoApiWorkers", result.optInt("autoApiWorkers", 10).coerceIn(9, 27))
            if (result.optString("authMode") !in setOf("manual", "autoApi", "autoVk", "externalHashes", "vkWorkspace")) result.put("authMode", "manual")
            result.put("validateVkHashes", false).put("allowHashRedistribution", false)
            return result
        }
        const val PROTO_TOTS = "ToTS"
        const val PROTO_JOREY = "Jorey"
        const val JOREY_VERSION = "0.1.0"

        /** WDTToR — Rust-клиент WDTT (WireGuard поверх TURN/DTLS). */
        const val PROTO_WDTT = "WDTToR"

        /** MRTT — Go-клиент MRTT: raw-IP пакеты поверх TURN звонков VK/MAX. */
        const val PROTO_MRTT = "MRTT"
        const val CSQTT_219_RELEASE = "2026.09.17.17.36"
        const val TOTS_RELEASE = "26.24.12.14.37"
        const val TOTS_RELEASE_COMMIT = "4a168f938958ff47f33c9eb34b567adc500f64d1"

        private val CSQTT_SHA = mapOf(
            "libclient-android-arm64-v8a.so" to "bbae52185d978036505aa30d2eda6c291e9e96dd96ce4c44043176df101a6fa9",
            "libclient-android-armeabi-v7a.so" to "711200953183df4ea3fdd997b3cc293ebf8ef032e3be3b302a890bf959585731",
            "libclient-android-x86_64.so" to "7c5e176ba41b763bd203bf283f32f6baa2f9e2ca1bba30185b14643290e1c901",
        )
        private val CSQTT219_SHA = mapOf(
            "libclient-android-arm64-v8a.so" to "ae4ba6f3a0a7a83a53ef647a424385ba5fb69432840128d350389552959a4026",
            "libclient-android-armeabi-v7a.so" to "a2780b92815b9a67ac8f3fa65b1cace581aed5bef2b280764cffed46077fc061",
            "libclient-android-x86_64.so" to "8ebfadf232233251c66249e448ce896fdfcf8e9038c9be3bc8fceb0f67fecc79",
        )
        private val CSQTTR_SHA = mapOf(
            "libclient-android-arm64-v8a.so" to "a04abb76443ca1edf57a86251042c2466ce588b85e89677818cdaf61f0ced284",
            "libclient-android-armeabi-v7a.so" to "f047be8fe37545ee6dd7ca08488cc3735aa3885a7ea41380349cdb4c2d49c959",
            "libclient-android-x86_64.so" to "bbeb1ddc608339a91c76966b82496082ae6066ea00f0e6941e471553a5d962bf",
        )
        private val ROVS_SHA = mapOf(
            "libclient-android-arm64-v8a.so" to "bc820183910d4417745e60210fe4a74c0284b158f95d237db4e16dab506cd839",
            "libclient-android-armeabi-v7a.so" to "91cffecd2f33d2bfb6b3a4aa0d57fae3abd26ce426461a258ebca7a8a3cef5a8",
            "libclient-android-x86_64.so" to "a4b9df601e5cac180038c11b7a32aab48e51505edc8a52e78b31fc56a0d20a18",
        )
        private const val TOTS_ANDROID_SHA = "f1c72eb4630dece89d419ae8f6afbfdb2676ab708439d1aad485bed88970a8fa"

        const val LATEST_CSQTT_URL =
            "https://raw.githubusercontent.com/Endlad2/csqtt-core/refs/heads/main/LATEST"
        const val LATEST_CSQTTR_URL =
            "https://raw.githubusercontent.com/Endlad2/csqttr-core/refs/heads/main/LATEST"
        const val CSQTTR_URL_TEMPLATE =
            "https://github.com/Endlad2/csqttr-core/releases/download/%s/%s"

        const val CSQTT_URL_TEMPLATE =
            "https://github.com/Endlad2/csqtt-core/releases/download/%s/%s"
        const val TOTS_ANDROID_URL =
            "https://github.com/Endlad2/ToTS/releases/download/%s/tots-android-multiabi.zip"
        const val WDTT_ANDROID_URL =
            "https://github.com/Endlad2/wdtt-rslib/releases/latest/download/wdtt-android-multiabi.zip"
        const val MRTT_ANDROID_URL =
            "https://github.com/Endlad2/MRTT/releases/latest/download/mrtt-android-multiabi.zip"

        const val PROXY_URL = "http://31.77.148.203:8855/?url="
        const val UA_BROWSER =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        const val UA_CURL = "curl/7.68.0"

        private val TUNCONF_RE = Pattern.compile("TUNCONF:([\\d.]+):([\\d.,]+)")
        private val TUNCONF_ALT_RE = Pattern.compile(
            "Tunnel IP:\\s*([\\d.]+)(?:/\\d+)?\\s*\\|\\s*DNS:\\s*([\\d.,]+)"
        )
        private val STATS_RE = Pattern.compile(
            "\\[СТАТИСТИКА\\]\\s*Активных:\\s*(\\d+)\\s*\\|\\s*Трафи[кф]+:\\s*([\\d.]+)"
        )
    }

    private val appDir = File(context.filesDir, "la-lune").apply { mkdirs() }
    private val coreDir = File(appDir, "core").apply { mkdirs() }
    private val logsFile = File(appDir, "logs.log")
    private val latestCsqtt = File(appDir, "LATEST.Csqtt")
    private val latestCsqtt219 = File(appDir, "LATEST.CSQTT-2.1.9")
    private val latestCsqttr = File(appDir, "LATEST.CSQTTR")
    private val latestRovs = File(appDir, "LATEST.RoVS")
    private val latestTots = File(appDir, "LATEST.ToTS")
    private val latestWdtt = File(appDir, "LATEST.WDTToR")
    private val latestMrtt = File(appDir, "LATEST.MRTT")

    // The core process is process-wide: a restarted Backend creates a new
    // CoreManager, and it must still be able to stop the core started by the
    // previous instance (otherwise it is orphaned, keeps port 52230 and its
    // VK/TURN streams, and the next connect fails with "port busy").
    private var coreProcess: Process?
        get() = activeCore
        set(value) { activeCore = value }

    @Volatile
    var isRunning: Boolean = false
        private set

    fun getCoreName(protocol: String): String? {
        val abi = android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: return null
        return when (protocol.uppercase()) {
            PROTO_CSQTT_219.uppercase() -> when {
                abi.contains("arm64") -> "libcsqtt219.so"
                abi.contains("armeabi-v7a") -> "libcsqtt219.so"
                abi.contains("arm") -> "libcsqtt219.so"
                abi.contains("x86_64") -> "libcsqtt219.so"
                else -> null
            }
            PROTO_ROVS.uppercase() -> when {
                abi.contains("arm64") -> "librovs-android-arm64-v8a.so"
                abi.contains("arm") -> "librovs-android-armeabi-v7a.so"
                abi.contains("x86_64") -> "librovs-android-x86_64.so"
                else -> null
            }
            PROTO_CSQTTR.uppercase() -> when {
                abi.contains("arm64") -> "libcsqttr-android-arm64-v8a.so"
                abi.contains("armeabi-v7a") || abi.contains("arm") -> "libcsqttr-android-armeabi-v7a.so"
                abi.contains("x86_64") -> "libcsqttr-android-x86_64.so"
                else -> null
            }
            PROTO_CSQTT.uppercase(), PROTO_CSQTT_251.uppercase() -> when {
                abi.contains("arm64") -> "libclient-android-arm64-v8a.so"
                abi.contains("arm") -> "libclient-android-armeabi-v7a.so"
                abi.contains("x86_64") -> "libclient-android-x86_64.so"
                else -> null
            }
            PROTO_TOTS.uppercase() -> "libtots.so"
            PROTO_JOREY.uppercase() -> "libjorey.so"
            // Android пакует исполняемые файлы как .so в jniLibs: ядро
            // запускается из nativeLibraryDir через ProcessBuilder.
            PROTO_WDTT.uppercase() -> "libwdtt.so"
            // MRTT: одно имя на все ABI, каталог ABI выбирает Android.
            PROTO_MRTT.uppercase() -> "libmrtt.so"
            else -> null
        }
    }

    private fun getRemoteAssetName(protocol: String): String? {
        return when (protocol.uppercase()) {
            PROTO_ROVS.uppercase(), PROTO_CSQTTR.uppercase() -> {
                // CSQTTR releases reuse the upstream client asset names, but are
                // stored under a protocol-specific filename inside LaLune.
                val abi = android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: return null
                when {
                    abi.contains("arm64") -> "libclient-android-arm64-v8a.so"
                    abi.contains("armeabi-v7a") || abi.contains("arm") -> "libclient-android-armeabi-v7a.so"
                    abi.contains("x86_64") -> "libclient-android-x86_64.so"
                    else -> null
                }
            }
            PROTO_CSQTT.uppercase(), PROTO_CSQTT_219.uppercase(), PROTO_CSQTT_251.uppercase() -> getCoreName(PROTO_CSQTT)
            PROTO_TOTS.uppercase() -> {
                val abi = android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: return null
                val abiDir = when {
                    abi.contains("arm64") -> "arm64-v8a"
                    abi.contains("armeabi-v7a") || abi.contains("arm") -> "armeabi-v7a"
                    abi.contains("x86_64") -> "x86_64"
                    else -> return null
                }
                "jniLibs/$abiDir/libtots.so"
            }
            PROTO_WDTT.uppercase() -> {
                val abi = android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: return null
                val abiDir = when {
                    abi.contains("arm64") -> "arm64-v8a"
                    abi.contains("armeabi-v7a") || abi.contains("arm") -> "armeabi-v7a"
                    abi.contains("x86_64") -> "x86_64"
                    else -> return null
                }
                "jniLibs/$abiDir/libwdtt.so"
            }
            PROTO_MRTT.uppercase() -> {
                val abi = android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: return null
                val abiDir = when {
                    abi.contains("arm64") -> "arm64-v8a"
                    abi.contains("armeabi-v7a") || abi.contains("arm") -> "armeabi-v7a"
                    abi.contains("x86_64") -> "x86_64"
                    else -> return null
                }
                "jniLibs/$abiDir/libmrtt.so"
            }
            else -> null
        }
    }

    fun getCorePath(protocol: String): String? {
        val name = getCoreName(protocol) ?: return null
        val native = File(context.applicationInfo.nativeLibraryDir, name)
        val cached = File(coreDir, name)
        val cachedReady = cached.exists() && cached.length() > 1024
        if (protocol.equals(PROTO_JOREY, ignoreCase = true)) {
            return native.takeIf { it.isFile }?.absolutePath
        }
        if (protocol.equals(PROTO_ROVS, ignoreCase = true)) {
            if (native.isFile) return native.absolutePath
            return if (cachedReady && readLatest(PROTO_ROVS) == ROVS_RELEASE) cached.absolutePath else null
        }
        if (protocol.equals(PROTO_TOTS, ignoreCase = true)) {
            // Android 10+ cannot reliably execute binaries stored in the
            // writable app files directory. The APK now ships libtots.so in
            // jniLibs, so always prefer the read-only native copy. The cached
            // copy remains only as a compatibility fallback for old APKs.
            if (native.exists()) return native.absolutePath
            return if (cachedReady) cached.absolutePath else null
        }
        if (protocol.equals(PROTO_MRTT, ignoreCase = true)) {
            // Та же логика, что и у ToTS: скачанное ядро MRTT важнее
            // встроенного, если ревизия в assets/LATEST.MRTT отличается.
            val bundled = bundledMrttRevision()
            if (bundled.isEmpty()) {
                // CI не положил маркер в APK — считаем скачанное ядро новее.
                if (cachedReady) return cached.absolutePath
                return if (native.exists()) native.absolutePath else null
            }
            if (cachedReady && readLatest(PROTO_MRTT) != bundled) {
                return cached.absolutePath
            }
            if (native.exists()) return native.absolutePath
            return if (cachedReady) cached.absolutePath else null
        }
        if (native.exists()) return native.absolutePath
        if (cachedReady) return cached.absolutePath
        return null
    }

    /// Ревизия ToTS-ядра, встроенного в APK (assets/LATEST.ToTS).
    fun bundledTotsRevision(): String = try {
        context.assets.open("flutter_assets/assets/LATEST.ToTS")
            .bufferedReader().use { it.readText().trim() }
    } catch (_: Exception) {
        ""
    }

    /**
     * Ревизия MRTT-ядра, встроенного в APK (assets/LATEST.MRTT).
     * Пустая строка — маркера нет: тогда приоритет у скачанного ядра.
     */
    fun bundledMrttRevision(): String {
        val candidates = listOf(
            "flutter_assets/assets/LATEST.MRTT",
            "assets/LATEST.MRTT",
        )
        for (path in candidates) {
            try {
                return context.assets.open(path).bufferedReader().use { it.readText().trim() }
            } catch (_: Exception) {
                // Пробуем следующий путь.
            }
        }
        return ""
    }

    fun readLatest(protocol: String = PROTO_CSQTT): String = try {
        if (protocol.equals(PROTO_JOREY, ignoreCase = true)) {
            if (getCorePath(protocol) != null) JOREY_VERSION else ""
        } else if (protocol.equals(PROTO_TOTS, ignoreCase = true) &&
            getCoreName(protocol)?.let { File(context.applicationInfo.nativeLibraryDir, it).isFile } == true
        ) {
            TOTS_RELEASE_COMMIT
        } else if (protocol.equals(PROTO_ROVS, ignoreCase = true) &&
            getCoreName(protocol)?.let { File(context.applicationInfo.nativeLibraryDir, it).isFile } == true
        ) {
            ROVS_RELEASE
        } else {
            val f = latestFileFor(protocol)
            if (f.exists()) f.readText().trim() else ""
        }
    } catch (_: Exception) { "" }

    private fun latestFileFor(protocol: String): File = when {
        protocol.equals(PROTO_ROVS, ignoreCase = true) -> latestRovs
        protocol.equals(PROTO_CSQTTR, ignoreCase = true) -> latestCsqttr
        protocol.equals(PROTO_CSQTT_219, ignoreCase = true) -> latestCsqtt219
        protocol.equals(PROTO_TOTS, ignoreCase = true) -> latestTots
        protocol.equals(PROTO_WDTT, ignoreCase = true) -> latestWdtt
        protocol.equals(PROTO_MRTT, ignoreCase = true) -> latestMrtt
        else -> latestCsqtt
    }

    fun fetchLatestVersion(protocol: String = PROTO_CSQTT): String? {
        if (protocol.equals(PROTO_ROVS, ignoreCase = true)) return ROVS_RELEASE
        if (protocol.equals(PROTO_CSQTT_219, ignoreCase = true)) return CSQTT_219_RELEASE
        if (protocol.equals(PROTO_CSQTT, ignoreCase = true) || protocol.equals(PROTO_CSQTT_251, ignoreCase = true)) return CSQTT_RELEASE
        if (protocol.equals(PROTO_CSQTTR, ignoreCase = true)) return CSQTTR_RELEASE
        if (protocol.equals(PROTO_TOTS, ignoreCase = true)) return TOTS_RELEASE_COMMIT
        if (protocol.equals(PROTO_JOREY, ignoreCase = true)) return JOREY_VERSION
        if (protocol.equals(PROTO_WDTT, ignoreCase = true)) return "latest"
        if (protocol.equals(PROTO_MRTT, ignoreCase = true)) return "latest"
        val baseUrl = when {
            protocol.equals(PROTO_CSQTTR, ignoreCase = true) -> LATEST_CSQTTR_URL
            else -> LATEST_CSQTT_URL
        }
        for (level in 1..3) {
            try {
                val url = when (level) {
                    1 -> baseUrl
                    else -> PROXY_URL + URLEncoder.encode(baseUrl, "UTF-8")
                }
                val conn = URL(url).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 30_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val text = BufferedReader(InputStreamReader(conn.inputStream)).readText().trim()
                    if (text.isNotEmpty() &&
                        !text.contains("Server error") &&
                        !text.contains("No connection adapters") &&
                        !text.contains("curl error")
                    ) {
                        return text
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "[NET][LEVEL $level] ${e.message}")
            }
        }
        return null
    }

    fun downloadCore(protocol: String = PROTO_CSQTT): Boolean {
        return when {
            protocol.equals(PROTO_CSQTT_219, ignoreCase = true) -> downloadCsqtt219()
            protocol.equals(PROTO_ROVS, ignoreCase = true) -> downloadRovs()
            protocol.equals(PROTO_CSQTTR, ignoreCase = true) -> downloadCsqttr()
            protocol.equals(PROTO_TOTS, ignoreCase = true) -> downloadTots()
            protocol.equals(PROTO_JOREY, ignoreCase = true) -> getCorePath(protocol) != null
            protocol.equals(PROTO_WDTT, ignoreCase = true) -> downloadWdtt()
            protocol.equals(PROTO_MRTT, ignoreCase = true) -> downloadMrtt()
            else -> downloadCsqtt()
        }
    }

    private fun downloadCsqtt(): Boolean {
        val name = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val version = CSQTT_RELEASE
        val sha = CSQTT_SHA[name] ?: return false
        val url = String.format(CSQTT_URL_TEMPLATE, version, name)
        Log.i(TAG, "[CORE] downloading CSQTT 2.5.1/latest $url")

        return downloadFrom(url, File(coreDir, getCoreName(PROTO_CSQTT)!!), sha).also { ok ->
            if (ok) try { latestCsqtt.writeText(version) } catch (_: Exception) {}
        }
    }

    private fun downloadRovs(): Boolean {
        val asset = getRemoteAssetName(PROTO_ROVS) ?: return false
        val local = getCoreName(PROTO_ROVS) ?: return false
        val sha = ROVS_SHA[asset] ?: return false
        if (File(context.applicationInfo.nativeLibraryDir, local).isFile) return true
        val ok = downloadFrom("https://github.com/Endlad2/RoVS/releases/download/$ROVS_RELEASE/$asset", File(coreDir, local), sha)
        if (ok) latestRovs.writeText(ROVS_RELEASE)
        return ok
    }

    private fun downloadCsqttr(): Boolean {
        val remoteName = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val localName = getCoreName(PROTO_CSQTTR) ?: return false
        val version = CSQTTR_RELEASE
        val sha = CSQTTR_SHA[remoteName] ?: return false
        val url = String.format(CSQTTR_URL_TEMPLATE, version, remoteName)
        Log.i(TAG, "[CORE] downloading CSQTTR $url")
        return downloadFrom(url, File(coreDir, localName), sha).also { ok ->
            if (ok) try { latestCsqttr.writeText(version) } catch (_: Exception) {}
        }
    }

    private fun downloadCsqtt219(): Boolean {
        val remoteName = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val localName = getCoreName(PROTO_CSQTT_219) ?: return false
        val sha = CSQTT219_SHA[remoteName] ?: return false
        val url = String.format(CSQTT_URL_TEMPLATE, CSQTT_219_RELEASE, remoteName)
        Log.i(TAG, "[CORE] downloading CSQTT 2.1.9 pinned release $url")
        return downloadFrom(url, File(coreDir, localName), sha).also { ok ->
            if (ok) try { latestCsqtt219.writeText(CSQTT_219_RELEASE) } catch (_: Exception) {}
        }
    }

    private fun downloadTots(): Boolean {
        val remoteEntry = getRemoteAssetName(PROTO_TOTS) ?: return false
        val totsUrl = String.format(TOTS_ANDROID_URL, TOTS_RELEASE)
        Log.i(TAG, "[CORE] downloading ToTS $totsUrl")
        for (level in 1..3) {
            try {
                val useUrl = if (level == 1) totsUrl
                    else PROXY_URL + URLEncoder.encode(totsUrl, "UTF-8")
                val conn = URL(useUrl).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 120_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val tmpZip = File(coreDir, "tots-android-multiabi.zip.tmp")
                    conn.inputStream.use { input -> FileOutputStream(tmpZip).use { input.copyTo(it) } }
                    if (tmpZip.length() < 1024) { tmpZip.delete(); continue }
                    if (sha256(tmpZip) != TOTS_ANDROID_SHA) {
                        Log.w(TAG, "[DOWNLOAD][ToTS][LEVEL $level] SHA-256 mismatch")
                        tmpZip.delete(); continue
                    }
                    val dest = File(coreDir, "libtots.so")
                    if (extractFileFromZip(tmpZip, remoteEntry, dest)) {
                        dest.setExecutable(true, false)
                        val version = TOTS_RELEASE_COMMIT
                        try { latestTots.writeText(version) } catch (_: Exception) {}
                        tmpZip.delete()
                        Log.i(TAG, "[CORE] ToTS extracted OK (${dest.length()} bytes, version=${version.ifEmpty { "latest" }})")
                        return true
                    }
                    tmpZip.delete()
                }
            } catch (e: Exception) {
                Log.w(TAG, "[DOWNLOAD][ToTS][LEVEL $level] ${e.message}")
            }
        }
        return false
    }

    /** Скачивает и распаковывает ядро WDTToR (libwdtt.so из multi-ABI zip). */
    private fun downloadWdtt(): Boolean {
        val remoteEntry = getRemoteAssetName(PROTO_WDTT) ?: return false
        Log.i(TAG, "[CORE] downloading WDTToR $WDTT_ANDROID_URL")
        for (level in 1..3) {
            try {
                val useUrl = if (level == 1) WDTT_ANDROID_URL
                    else PROXY_URL + URLEncoder.encode(WDTT_ANDROID_URL, "UTF-8")
                val conn = URL(useUrl).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 120_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val tmpZip = File(coreDir, "wdtt-android-multiabi.zip.tmp")
                    conn.inputStream.use { input -> FileOutputStream(tmpZip).use { input.copyTo(it) } }
                    if (tmpZip.length() < 1024) { tmpZip.delete(); continue }
                    val dest = File(coreDir, "libwdtt.so")
                    if (extractFileFromZip(tmpZip, remoteEntry, dest)) {
                        dest.setExecutable(true, false)
                        try { latestWdtt.writeText("latest") } catch (_: Exception) {}
                        tmpZip.delete()
                        Log.i(TAG, "[CORE] WDTToR extracted OK (${dest.length()} bytes)")
                        return true
                    }
                    tmpZip.delete()
                }
            } catch (e: Exception) {
                Log.w(TAG, "[DOWNLOAD][WDTToR][LEVEL $level] ${e.message}")
            }
        }
        return false
    }

    /** Скачивает и распаковывает ядро MRTT (libmrtt.so из multi-ABI zip). */
    private fun downloadMrtt(): Boolean {
        val remoteEntry = getRemoteAssetName(PROTO_MRTT) ?: return false
        Log.i(TAG, "[CORE] downloading MRTT $MRTT_ANDROID_URL")
        for (level in 1..3) {
            try {
                val useUrl = if (level == 1) MRTT_ANDROID_URL
                    else PROXY_URL + URLEncoder.encode(MRTT_ANDROID_URL, "UTF-8")
                val conn = URL(useUrl).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 120_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val tmpZip = File(coreDir, "mrtt-android-multiabi.zip.tmp")
                    conn.inputStream.use { input -> FileOutputStream(tmpZip).use { input.copyTo(it) } }
                    if (tmpZip.length() < 1024) { tmpZip.delete(); continue }
                    val dest = File(coreDir, "libmrtt.so")
                    if (extractFileFromZip(tmpZip, remoteEntry, dest)) {
                        dest.setExecutable(true, false)
                        // Версия из архива: по ней getCorePath понимает, что
                        // скачанное ядро новее встроенного в APK.
                        val version = listOf("LATEST.MRTT", "LATEST")
                            .map { name -> extractTextFromZip(tmpZip, name) }
                            .firstOrNull { it.isNotEmpty() }
                            .orEmpty()
                        try { latestMrtt.writeText(version.ifEmpty { "latest" }) } catch (_: Exception) {}
                        tmpZip.delete()
                        Log.i(TAG, "[CORE] MRTT extracted OK (${dest.length()} bytes, version=${version.ifEmpty { "latest" }})")
                        return true
                    }
                    tmpZip.delete()
                }
            } catch (e: Exception) {
                Log.w(TAG, "[DOWNLOAD][MRTT][LEVEL $level] ${e.message}")
            }
        }
        return false
    }

    private fun extractFileFromZip(zip: File, entryName: String, dest: File): Boolean {
        return try {
            java.util.zip.ZipFile(zip).use { zf ->
                val entry = zf.entries().asSequence()
                    .firstOrNull { it.name.replace('\\', '/').endsWith(entryName) }
                    ?: return false
                zf.getInputStream(entry).use { input ->
                    FileOutputStream(dest).use { output -> input.copyTo(output) }
                }
            }
            dest.length() > 1024
        } catch (e: Exception) {
            Log.w(TAG, "extractFileFromZip: ${e.message}")
            false
        }
    }

    /// Читает небольшой текстовый файл из архива (например LATEST.ToTS).
    private fun extractTextFromZip(zip: File, entryName: String): String = try {
        java.util.zip.ZipFile(zip).use { zf ->
            val entry = zf.entries().asSequence()
                .firstOrNull { it.name.replace('\\', '/') == entryName }
            if (entry == null || entry.size > 4096) ""
            else zf.getInputStream(entry).bufferedReader().use { it.readText().trim() }
        }
    } catch (_: Exception) {
        ""
    }

    private fun downloadFrom(baseUrl: String, dest: File, expectedSha: String? = null): Boolean {
        for (level in 1..3) {
            try {
                val useUrl = when (level) {
                    1 -> baseUrl
                    else -> PROXY_URL + URLEncoder.encode(baseUrl, "UTF-8")
                }
                val conn = URL(useUrl).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 60_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val tmp = File(dest.parentFile, dest.name + ".tmp")
                    conn.inputStream.use { input ->
                        FileOutputStream(tmp).use { output -> input.copyTo(output) }
                    }
                    val verified = expectedSha == null || run {
                        val md = java.security.MessageDigest.getInstance("SHA-256")
                        tmp.inputStream().use { input ->
                            val buf = ByteArray(65536)
                            while (true) {
                                val n = input.read(buf)
                                if (n < 0) break
                                md.update(buf, 0, n)
                            }
                        }
                        md.digest().joinToString("") { "%02x".format(it.toInt() and 255) } == expectedSha
                    }
                    if (tmp.length() > 1024 && verified) {
                        if (dest.exists()) dest.delete()
                        tmp.renameTo(dest)
                        dest.setExecutable(true, false)
                        return true
                    }
                    tmp.delete()
                }
            } catch (e: Exception) {
                Log.w(TAG, "[DOWNLOAD][LEVEL $level] ${e.message}")
            }
        }
        return false
    }

    private fun sha256(file: File): String {
        val md = java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(65536)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
    }

    fun startCore(
        protocol: String = PROTO_CSQTT,
        peer: String = "",
        password: String = "",
        hashes: String = "",
        args: List<String>? = null,
        mrttBinding: String = "",
        vkBootstrapToken: String? = null,
        joreyLink: String? = null,
        onLog: (String) -> Unit,
    ): Boolean {
        val corePath = getCorePath(protocol) ?: run {
            Log.e(TAG, "[CORE] $protocol not installed")
            return false
        }

        val finalArgs = if (args != null) {
            listOf(corePath) + args
        } else if (protocol.equals(PROTO_WDTT, ignoreCase = true)) {
            buildWdttArgs(corePath, peer, password, hashes)
        } else if (protocol.equals(PROTO_MRTT, ignoreCase = true)) {
            buildMrttArgs(corePath, peer, password, hashes, mrttBinding)
        } else {
            buildCsqttArgs(
                corePath, protocol, peer, password, hashes,
                autoVk = vkBootstrapToken != null,
            )
        }

        // Never start a second core next to a running/orphaned one (port 52230).
        stopCore()
        killStaleCores(context)
        try { Thread.sleep(300) } catch (_: InterruptedException) {}

        return try {
            logsFile.writeText("")
            onLog("[CORE] starting: ${redactCoreArgs(finalArgs).joinToString(" ")}")

            val pb = ProcessBuilder(finalArgs)
            if (protocol.equals(PROTO_ROVS, ignoreCase = true)) {
                pb.environment()["ROVS_PASSWORD"] = password
            } else if (protocol.equals(PROTO_CSQTTR, ignoreCase = true)) {
                pb.environment()["CSQTT_PASSWORD"] = password
            }
            if (protocol.equals(PROTO_TOTS, ignoreCase = true)) {
                val session = File(context.filesDir, "la-lune/session.wb-session")
                if (session.isFile) pb.environment()["TOTS_WB_CHAT_SESSION_FILE"] = session.absolutePath
                // MAX получает TURN из скрытого WebView (см. MaxTurnBridge), поэтому
                // ядру достаточно указать файл с готовым назначением. Путь задаётся
                // всегда: файл может появиться позже, а воркеры повторяют bootstrap.
                pb.environment()["TOTS_MAX_TURN_FILE"] =
                    File(context.filesDir, "la-lune/max-turn.json").absolutePath
                // Dion отдаёт TURN через аккаунт пользователя. WebView входит в
                // Dion и заранее получает назначение, ядро только читает файл.
                pb.environment()["TOTS_DION_TURN_FILE"] =
                    File(context.filesDir, "la-lune/dion-turn.json").absolutePath
                pb.environment()["TOTS_DION_SESSION_FILE"] =
                    File(context.filesDir, "la-lune/dion-session.json").absolutePath
            }
            if (protocol.equals(PROTO_MRTT, ignoreCase = true)) {
                // Серверная привязка VK/MAX: Go-клиент читает ключ доступа из
                // окружения (пароль и grant в аргументы не попадают).
                if (mrttBinding.isNotBlank()) {
                    val env = mrttBindingEnv(mrttBinding)
                    if (env.isEmpty()) {
                        // Ядро без MRTT_BINDING_* не сможет взять TURN у VPS:
                        // лучше не стартовать, чем поднимать пустой туннель.
                        Log.e(TAG, "[CORE] MRTT binding is set but no account could be selected")
                        onLog("[CORE] MRTT binding error: no account selected")
                        return false
                    }
                    env.forEach { (key, value) -> pb.environment()[key] = value }
                }
            }
            pb.redirectErrorStream(true)
            pb.directory(coreDir)

            val proc = pb.start()
            if (joreyLink != null) {
                try {
                    proc.outputStream.write((joreyLink.trim() + "\n").toByteArray())
                    proc.outputStream.flush()
                } catch (_: Exception) {
                    proc.destroy()
                    onLog("[CORE] Не удалось передать профиль Jorey")
                    return false
                }
            }
            // Кадр авторизации ВК идёт по stdin, а не аргументом: аргументы
            // видны в /proc любому процессу, stdin принадлежит только ядру.
            // Ядро читает ровно одну строку и дальше получает хеши само.
            if (vkBootstrapToken != null) {
                val json = org.json.JSONObject().put("token", vkBootstrapToken).toString()
                val encoded = android.util.Base64.encodeToString(
                    json.toByteArray(), android.util.Base64.NO_WRAP,
                )
                try {
                    proc.outputStream.write("VK_JS_BOOTSTRAP:$encoded\n".toByteArray())
                    proc.outputStream.flush()
                } catch (_: Exception) {
                    proc.destroy()
                    onLog("[CORE] Не удалось передать авторизацию ВК ядру")
                    return false
                }
            }
            coreProcess = proc
            isRunning = true

            Thread {
                try {
                    val reader = BufferedReader(InputStreamReader(proc.inputStream))
                    var line: String?
                    while (reader.readLine().also { line = it } != null) {
                        val l = line ?: continue
                        val safe = LogRedactor.redact(l)
                        try { logsFile.appendText(safe + "\n") } catch (_: Exception) {}
                        onLog(safe)
                    }
                } catch (_: Exception) {}
                if (coreProcess === proc) isRunning = false
                onLog("[CORE] process exited")
            }.apply { isDaemon = true }.start()

            try { Thread.sleep(140) } catch (_: InterruptedException) {}
            val immediateExitCode = try { proc.exitValue() } catch (_: IllegalThreadStateException) { null }
            if (immediateExitCode != null) {
                isRunning = false
                onLog("[CORE] process exited immediately (code=$immediateExitCode)")
                coreProcess = null
                false
            } else {
                onLog("[CORE] process started")
                true
            }
        } catch (e: Exception) {
            Log.e(TAG, "[CORE] start failed: ${e.message}", e)
            onLog("[CORE] start failed: ${e.message}")
            false
        }
    }

    /**
     * Аргументы ядра WDTToR.
     *
     * Ядро само поднимает WireGuard (boringtun) и TUN, поэтому LaLune не создаёт
     * интерфейс. Пароль передаётся через --password, хеши — через --vk; режим
     * АвтоAPI переиспользует настройку wdttVkAuthMode и токен VK, который ядро
     * читает из файла, если он есть.
     */
    private fun buildWdttArgs(
        corePath: String,
        peer: String,
        password: String,
        hashes: String,
    ): List<String> {
        val settings = readSettings()

        var workers = settings.optInt("wdttWorkers", 9)
        workers = ((workers.coerceIn(9, 108)) / 9) * 9
        if (workers < 9) workers = 9

        val obfs = settings.optString("wdttObfs", "audio").let {
            if (it == "video") "video" else "audio"
        }
        // --vk-auth-mode управляет тем, как ядро получает TURN-креды у VK
        // (vkcalls или legacy), а не источником хешей. Источник хешей —
        // wdttVkAuthMode: в ручном режиме они из конфига, в АвтоAPI их
        // подставляет бэкенд перед запуском.
        val vkAuthMode = settings.optString("vkAuthMode", "vkcalls").let {
            if (it == "legacy") "legacy" else "vkcalls"
        }
        // Порт пакетного режима и порт WireGuard-эндпоинта должны различаться,
        // поэтому сверху ограничиваем 65534: соседний порт остаётся валидным.
        val localPort = settings.optInt("wdttLocalPort", 9000).coerceIn(1024, 65534)
        val wgPort = localPort + 1
        val deviceId = settings.optString("wdttDeviceId", "").trim()

        val normalized = hashes.replace(' ', ',').replace('\t', ',')
            .replace('\n', ',').replace('\r', ',')
        val clean = normalized.split(',').map { it.trim() }.filter { it.isNotEmpty() }

        val args = mutableListOf(
            corePath,
            "--peer", peer,
            "--password", password,
            "--workers", workers.toString(),
            "--obfs", obfs,
            "--vk-auth-mode", vkAuthMode,
            // На Android интерфейс создаёт VpnService, а ядро принимает от
            // него сырые IP-пакеты: /dev/net/tun здесь недоступен без root.
            "--packet-port", "127.0.0.1:$localPort",
            "--listen", "127.0.0.1:$wgPort",
            // События нужны бэкенду, чтобы увидеть READY и статистику.
            "--events",
            "--log-level", "info",
        )
        if (clean.isNotEmpty()) {
            args.add("--vk")
            args.add(clean.joinToString(","))
        }
        if (deviceId.isNotEmpty()) {
            args.add("--device-id")
            args.add(deviceId)
        }
        return args
    }

    // ============================================================
    //  MRTT
    // ============================================================

    /**
     * Аргументы ядра MRTT.
     *
     * Ядро работает в packet-режиме: слушает `-listen 127.0.0.1:52230` и
     * обменивается сырыми IP-пакетами с UDP-мостом LaLuneVpnService — тот же
     * порт, что у CSQTT, поэтому VpnService не меняется.
     *
     * [mrttBinding] — JSON серверной привязки TURN из конфига (v3-ссылка).
     * При привязке свой аккаунт VK/MAX не нужен: ключ доступа уходит в
     * окружение процесса (MRTT_BINDING_*), а не в аргументы.
     */
    private fun buildMrttArgs(
        corePath: String,
        peer: String,
        password: String,
        hashes: String,
        mrttBinding: String = "",
    ): List<String> {
        val settings = readSettings()

        val workers = settings.optInt("mrttWorkers", 9).coerceIn(1, 162)
        val obfs = if (settings.optString("mrttObfs", "audio").equals("video", ignoreCase = true)) {
            "video"
        } else {
            "audio"
        }
        val turnTransport =
            if (settings.optString("mrttTurnTransport", "udp").equals("tcp", ignoreCase = true)) "tcp" else "udp"
        val captchaMode = settings.optString("mrttCaptchaMode", "auto").lowercase().let {
            if (it == "wv" || it == "rjs") it else "auto"
        }
        val nativeSrtp = settings.optString("mrttNativeSrtp", "auto").lowercase().let {
            if (it == "dtls" || it == "wrap") it else "auto"
        }
        // Пустой -go-dns означает дефолт ядра (yandex): передаём явно.
        val goDns = settings.optString("mrttGoDns", "").trim().ifEmpty { "yandex" }
        val deviceId = mrttDeviceId(settings)
        val hasBinding = mrttBinding.isNotBlank()

        val args = mutableListOf(
            corePath,
            "-peer", peer,
            "-password", password,
            "-n", workers.toString(),
            "-listen", "127.0.0.1:52230",
            "-mode", "packet",
            "-device-id", deviceId,
            "-obfs", obfs,
            "-turn-transport", turnTransport,
            "-go-dns", goDns,
            "-captcha-mode", captchaMode,
            "-vk-auth", "account",
            "-native-srtp", nativeSrtp,
        )
        if (settings.optBoolean("mrttNotls", false)) args.add("-notls")

        // При серверной привязке TURN выдаёт VPS: ни -vk, ни -turn не нужны
        // (ключ доступа приходит в окружении, см. mrttBindingEnv).
        if (!hasBinding) {
            val turnHosts = settings.optString("mrttTurnHosts", "").trim()
            if (turnHosts.isNotEmpty()) {
                args.add("-turn")
                args.add(turnHosts)
            }
            if (settings.optBoolean("mrttMaxEnabled", false)) {
                // Личный MAX: TURN пишет скрытый WebView (MaxTurnBridge) в
                // max-turn.json, ядро перечитывает файл, когда назначение
                // истекает.
                args.add("-personal-max")
                args.add("-vk")
                args.add("personal-max")
                args.add("-max-turn-file")
                args.add(File(appDir, "max-turn.json").absolutePath)
            } else {
                val normalized = hashes.replace(' ', ',').replace('\t', ',')
                    .replace('\n', ',').replace('\r', ',')
                val clean = normalized.split(',').map { it.trim() }
                    .filter { it.isNotEmpty() }
                    .take(10)
                if (clean.isNotEmpty()) {
                    args.add("-vk")
                    args.add(clean.joinToString(","))
                }
            }
        }
        return args
    }

    /**
     * Переменные окружения серверной привязки MRTT. Пустая карта — привязки
     * нет (тогда работают личный MAX или VK-хеши из аргументов).
     */
    private fun mrttBindingEnv(mrttBinding: String): Map<String, String> {
        val provider = readSettings().optString("mrttBindingProvider", "").trim()
        val entry = selectMrttBinding(mrttBinding, provider).first ?: return emptyMap()
        val env = LinkedHashMap<String, String>()
        env["MRTT_BINDING_PROVIDER"] = entry.optString("provider", "").trim()
        env["MRTT_BINDING_URL"] = entry.optString("url", "").trim()
        env["MRTT_BINDING_GRANT"] = entry.optString("grant", "").trim()
        val pin = entry.optString("pin", "").trim()
        if (pin.isNotEmpty()) env["MRTT_BINDING_PIN"] = pin
        val dnsDomain = entry.optString("dns", "").trim()
        val dnsKey = entry.optString("dk", "").trim()
        if (dnsDomain.isNotEmpty() && dnsKey.isNotEmpty()) {
            env["MRTT_BINDING_DNS_DOMAIN"] = dnsDomain
            env["MRTT_BINDING_DNS_KEY"] = dnsKey
            // Клиент DNS-туннеля (MDTT) ставится в nativeLibraryDir рядом с ядром.
            val tunnel = File(context.applicationInfo.nativeLibraryDir, "libmdtt.so")
            if (tunnel.isFile) env["MRTT_DNS_TUNNEL_BIN"] = tunnel.absolutePath
        }
        return env
    }

    /**
     * Проверяет серверную привязку до запуска ядра: null — всё в порядке,
     * иначе текст ошибки для API (например в ссылке нет выбранного провайдера).
     */
    fun mrttBindingError(mrttBinding: String, provider: String = ""): String? =
        selectMrttBinding(mrttBinding, provider).second

    /**
     * Активная привязка: `mrttBindingProvider` (vk/max) важнее `selected` из
     * ссылки. Первый элемент — привязка, второй — ошибка.
     */
    private fun selectMrttBinding(
        mrttBinding: String,
        provider: String,
    ): Pair<org.json.JSONObject?, String?> {
        if (mrttBinding.isBlank()) return null to null
        val root = try {
            org.json.JSONObject(mrttBinding)
        } catch (_: Exception) {
            return null to "Некорректная привязка TURN в ссылке MRTT"
        }
        val entries = try {
            mrttBindingEntries(root)
        } catch (e: IllegalArgumentException) {
            return null to e.message
        }
        val requested = provider.trim().lowercase()
        val selected = if (requested == "vk" || requested == "max") {
            requested
        } else {
            // Одиночная привязка (без массива bindings) не несёт `selected`:
            // тогда активен её единственный провайдер.
            root.optString("selected", "").trim()
                .ifEmpty { entries.first().optString("provider", "").trim() }
        }
        val entry = entries.firstOrNull { it.optString("provider", "").trim() == selected }
            ?: return null to "В этой привязке MRTT нет аккаунта ${selected.uppercase()}"
        return entry to null
    }

    /** Привязки из JSON: массив `bindings` или одиночный объект. */
    private fun mrttBindingEntries(root: org.json.JSONObject): List<org.json.JSONObject> {
        val raw = root.opt("bindings")
        val entries: List<org.json.JSONObject> = when (raw) {
            null -> listOf(root)
            is org.json.JSONArray -> (0 until raw.length()).map { index ->
                raw.optJSONObject(index)
                    ?: throw IllegalArgumentException("Некорректный список привязок TURN")
            }
            is org.json.JSONObject -> listOf(raw)
            else -> throw IllegalArgumentException("Некорректный список привязок TURN")
        }
        require(entries.size in 1..2) { "Привязка MRTT должна содержать один или два аккаунта" }
        return entries
    }

    /**
     * Device ID для ядра MRTT: настройка `mrttDeviceId`, иначе ANDROID_ID
     * (его же использует приложение MRTT).
     */
    private fun mrttDeviceId(settings: org.json.JSONObject): String {
        val configured = settings.optString("mrttDeviceId", "").trim()
        if (configured.isNotEmpty()) return configured
        val androidId = try {
            android.provider.Settings.Secure.getString(
                context.contentResolver,
                android.provider.Settings.Secure.ANDROID_ID,
            ).orEmpty().trim()
        } catch (_: Exception) {
            ""
        }
        return androidId.ifEmpty { "unknown" }
    }

    private fun readSettings(): org.json.JSONObject {
        val settingsFile = File(appDir, "settings.json")
        return if (settingsFile.exists()) {
            try { org.json.JSONObject(settingsFile.readText()) }
            catch (_: Exception) { org.json.JSONObject() }
        } else {
            org.json.JSONObject()
        }
    }

    /** buildCsqttArgs: deviceId УБРАН — новое ядро его не принимает. */
    private fun buildCsqttArgs(
        corePath: String,
        protocol: String,
        peer: String,
        password: String,
        hashes: String,
        autoVk: Boolean = false,
    ): List<String> {
        val settings = effectiveSettings(readSettings(), protocol)
        val isRovs = protocol.equals(PROTO_ROVS, ignoreCase = true)
        val workspace = isRovs && settings.optString("authMode") == "vkWorkspace"

        var workers = settings.optInt("workers", 9)
        if (workers < 1) workers = 9
        if (workers > 127) workers = 127

        val obfs = settings.optString("obfs", "video")
        val fingerprint = settings.optString("fingerprint", "firefox")
        val clientIds = settings.optString("clientIds", "8202606,6287487")
        val vkAuthMode = settings.optString("vkAuthMode", "vkcalls")
        val captchaMode = settings.optString("captchaMode", "auto")
        val turnTransport = settings.optString("turnTransport", "udp")
        val deviceId = settings.optString("deviceId", "unknown").trim().ifEmpty { "unknown" }

        val normalized = hashes.replace(' ', ',').replace('\t', ',')
            .replace('\n', ',').replace('\r', ',')
        val clean = normalized.split(',').map { it.trim() }
            .filter { it.isNotEmpty() }
            .take(6)

        val isCsqttr = protocol.equals(PROTO_CSQTTR, ignoreCase = true)
        if (isCsqttr || isRovs || autoVk) {
            val hashMode = if (autoVk) "auto_js" else "manual"
            val vkAuthMode = if (autoVk) "auto_js"
                else settings.optString("vkAuthMode", "vkcalls").ifBlank { "vkcalls" }
            val args = mutableListOf(
                corePath,
                "--peer", peer,
                "--vk-hash-mode", hashMode,
                "--vk-auth-mode", vkAuthMode,
                "--listen", "127.0.0.1:52230",
                "-n", workers.toString(),
                "--obfs", obfs,
                "--fingerprint", fingerprint,
                "--client-ids", clientIds,
                "--captcha-mode", captchaMode,
                "--turn-transport", turnTransport,
            )
            if (isRovs) {
                args.add("--provider")
                args.add(if (workspace) "vk_workspace" else "vk_calls")
            }
            if (!isCsqttr && !isRovs) {
                args.add("--password")
                args.add(password)
                if (protocol.equals(PROTO_CSQTT_219, ignoreCase = true) && deviceId.isNotEmpty()) {
                    args.add("--device-id")
                    args.add(deviceId)
                }
            }
            if (!workspace && !autoVk && clean.isNotEmpty()) {
                args.add("--vk")
                args.add(clean.joinToString(","))
            }
            val turnHost = settings.optString("turnHost", "")
            if (turnHost.isNotEmpty()) { args.add("--turn"); args.add(turnHost) }
            val turnPort = settings.optString("turnPort", "")
            if (turnPort.isNotEmpty()) { args.add("--port"); args.add(turnPort) }
            if (settings.optBoolean("allowHashRedistribution", false)) {
                args.add("--allow-hash-redistribution")
            }
            if (!autoVk && settings.optBoolean("validateVkHashes", false)) {
                args.add("--validate-vk-hashes")
            }
            return args
        }

        val args = mutableListOf(
            corePath,
            "-peer", peer,
            "-password", password,
            "-n", workers.toString(),
            "-listen", "127.0.0.1:52230",
            "-obfs", obfs,
            "-fingerprint", fingerprint,
            "-client-ids", clientIds,
            "-vk-auth-mode", vkAuthMode,
            "-captcha-mode", captchaMode,
            "-turn-transport", turnTransport,
            // deviceId УБРАН.
        )
        if (clean.isNotEmpty()) {
            args.add("-vk")
            args.add(clean.joinToString(","))
        }
        if (protocol.equals(PROTO_CSQTT_219, ignoreCase = true) && deviceId.isNotEmpty()) {
            args.add("--device-id")
            args.add(deviceId)
        }
        return args
    }

    private fun redactCoreArgs(args: List<String>): List<String> {
        // Allow-list: only values of known non-secret flags are printed, every
        // other flag value (tokens, ids, urls, device id, ...) is redacted.
        val safeFlags = setOf(
            "-n", "-listen", "--listen", "-obfs", "-fingerprint", "-client-ids",
            "-vk-auth-mode", "--vk-auth-mode", "-vk-hash-mode", "--vk-hash-mode",
            "-captcha-mode", "-turn-transport", "--transport", "--client-ip",
            "--tcp-recovery", "--mode", "--socks5", "--webrtc-port",
            "--turn-port", "--provider", "--n", "--workers_percent", "--mtu",
            "--tun-fd", "--relay-only",
            // WDTToR
            "--obfs", "--vk-auth-mode", "--listen", "--workers", "--device-id",
            "--log-level", "--tun-name", "--mtu",
            // MRTT: значения этих флагов не секретные. Пароль (-password),
            // хеши (-vk), device id, TURN-хосты и путь к max-turn.json
            // остаются скрытыми (grant вообще не попадает в argv, он в env).
            "-mode", "-listen", "-go-dns", "-native-srtp", "-vk-auth"
        )
        var redactNext = false
        return args.mapIndexed { i, arg ->
            when {
                redactNext -> { redactNext = false; "[redacted]" }
                arg.startsWith("-") && arg.contains("=") -> {
                    val name = arg.substringBefore("=")
                    if (name in safeFlags) arg else "$name=[redacted]"
                }
                arg.startsWith("-") -> {
                    val next = args.getOrNull(i + 1)
                    redactNext = arg !in safeFlags && next != null && !next.startsWith("-")
                    arg
                }
                i == 0 -> arg.substringAfterLast('/')
                else -> arg
            }
        }
    }

    fun stopCore() {
        isRunning = false
        try {
            coreProcess?.destroy()
            coreProcess = null
        } catch (e: Exception) {
            Log.w(TAG, "[CORE] stop: ${e.message}")
        }
    }

    fun parseTunconf(line: String): Pair<String, String>? {
        TUNCONF_RE.matcher(line).let { m ->
            if (m.find()) return m.group(1) to m.group(2)
        }
        TUNCONF_ALT_RE.matcher(line).let { m ->
            if (m.find()) return m.group(1) to m.group(2)
        }
        return null
    }

    fun parseStats(line: String): Pair<Int, Double>? {
        STATS_RE.matcher(line).let { m ->
            if (m.find()) {
                val active = m.group(1).toIntOrNull() ?: 0
                val traffic = m.group(2).toDoubleOrNull() ?: 0.0
                return active to traffic
            }
        }
        return null
    }
}
