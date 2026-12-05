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
        const val PROTO_TOTS = "ToTS"

        /** WDTToR — Rust-клиент WDTT (WireGuard поверх TURN/DTLS). */
        const val PROTO_WDTT = "WDTToR"
        const val CSQTT_219_RELEASE = "2026.09.17.17.36"

        const val LATEST_CSQTT_URL =
            "https://raw.githubusercontent.com/Endlad2/csqtt-core/refs/heads/main/LATEST"
        const val LATEST_CSQTTR_URL =
            "https://raw.githubusercontent.com/Endlad2/csqttr-core/refs/heads/main/LATEST"
        const val CSQTTR_URL_TEMPLATE =
            "https://github.com/Endlad2/csqttr-core/releases/download/%s/%s"

        const val CSQTT_URL_TEMPLATE =
            "https://github.com/Endlad2/csqtt-core/releases/download/%s/%s"
        const val TOTS_ANDROID_URL =
            "https://github.com/Endlad2/LaLune/releases/latest/download/tots-android-multiabi.zip"
        const val WDTT_ANDROID_URL =
            "https://github.com/Endlad2/wdtt-rslib/releases/latest/download/wdtt-android-multiabi.zip"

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
    private val latestTots = File(appDir, "LATEST.ToTS")
    private val latestWdtt = File(appDir, "LATEST.WDTToR")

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
            // Android пакует исполняемые файлы как .so в jniLibs: ядро
            // запускается из nativeLibraryDir через ProcessBuilder.
            PROTO_WDTT.uppercase() -> "libwdtt.so"
            else -> null
        }
    }

    private fun getRemoteAssetName(protocol: String): String? {
        return when (protocol.uppercase()) {
            PROTO_CSQTTR.uppercase() -> {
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
            else -> null
        }
    }

    fun getCorePath(protocol: String): String? {
        val name = getCoreName(protocol) ?: return null
        val native = File(context.applicationInfo.nativeLibraryDir, name)
        val cached = File(coreDir, name)
        val cachedReady = cached.exists() && cached.length() > 1024
        if (protocol.equals(PROTO_TOTS, ignoreCase = true)) {
            // Ядро ToTS обновляется отдельно от APK. Скачанное ядро новее
            // встроенного, если его ревизия отличается от той, что лежит в
            // assets APK: иначе исправления провайдеров (например MAX без
            // токена) не доезжали бы до пользователя.
            val bundled = bundledTotsRevision()
            if (cachedReady && bundled.isNotEmpty() && readLatest(PROTO_TOTS) != bundled) {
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

    fun readLatest(protocol: String = PROTO_CSQTT): String = try {
        val f = latestFileFor(protocol)
        if (f.exists()) f.readText().trim() else ""
    } catch (_: Exception) { "" }

    private fun latestFileFor(protocol: String): File = when {
        protocol.equals(PROTO_CSQTTR, ignoreCase = true) -> latestCsqttr
        protocol.equals(PROTO_CSQTT_219, ignoreCase = true) -> latestCsqtt219
        protocol.equals(PROTO_TOTS, ignoreCase = true) -> latestTots
        protocol.equals(PROTO_WDTT, ignoreCase = true) -> latestWdtt
        else -> latestCsqtt
    }

    fun fetchLatestVersion(protocol: String = PROTO_CSQTT): String? {
        if (protocol.equals(PROTO_CSQTT_219, ignoreCase = true)) return CSQTT_219_RELEASE
        if (protocol.equals(PROTO_TOTS, ignoreCase = true)) return "latest"
        if (protocol.equals(PROTO_WDTT, ignoreCase = true)) return "latest"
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
            protocol.equals(PROTO_CSQTTR, ignoreCase = true) -> downloadCsqttr()
            protocol.equals(PROTO_TOTS, ignoreCase = true) -> downloadTots()
            protocol.equals(PROTO_WDTT, ignoreCase = true) -> downloadWdtt()
            else -> downloadCsqtt()
        }
    }

    private fun downloadCsqtt(): Boolean {
        val name = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val version = fetchLatestVersion(PROTO_CSQTT) ?: return false
        val url = String.format(CSQTT_URL_TEMPLATE, version, name)
        Log.i(TAG, "[CORE] downloading CSQTT 2.5.1/latest $url")

        return downloadFrom(url, File(coreDir, getCoreName(PROTO_CSQTT)!!)).also { ok ->
            if (ok) try { latestCsqtt.writeText(version) } catch (_: Exception) {}
        }
    }

    private fun downloadCsqttr(): Boolean {
        val remoteName = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val localName = getCoreName(PROTO_CSQTTR) ?: return false
        val version = fetchLatestVersion(PROTO_CSQTTR) ?: return false
        val url = String.format(CSQTTR_URL_TEMPLATE, version, remoteName)
        Log.i(TAG, "[CORE] downloading CSQTTR $url")
        return downloadFrom(url, File(coreDir, localName)).also { ok ->
            if (ok) try { latestCsqttr.writeText(version) } catch (_: Exception) {}
        }
    }

    private fun downloadCsqtt219(): Boolean {
        val remoteName = getRemoteAssetName(PROTO_CSQTT) ?: return false
        val localName = getCoreName(PROTO_CSQTT_219) ?: return false
        val url = String.format(CSQTT_URL_TEMPLATE, CSQTT_219_RELEASE, remoteName)
        Log.i(TAG, "[CORE] downloading CSQTT 2.1.9 pinned release $url")
        return downloadFrom(url, File(coreDir, localName)).also { ok ->
            if (ok) try { latestCsqtt219.writeText(CSQTT_219_RELEASE) } catch (_: Exception) {}
        }
    }

    private fun downloadTots(): Boolean {
        val remoteEntry = getRemoteAssetName(PROTO_TOTS) ?: return false
        Log.i(TAG, "[CORE] downloading ToTS $TOTS_ANDROID_URL")
        for (level in 1..3) {
            try {
                val useUrl = if (level == 1) TOTS_ANDROID_URL
                    else PROXY_URL + URLEncoder.encode(TOTS_ANDROID_URL, "UTF-8")
                val conn = URL(useUrl).openConnection() as HttpURLConnection
                conn.connectTimeout = 30_000
                conn.readTimeout = 120_000
                conn.setRequestProperty("User-Agent", if (level == 3) UA_CURL else UA_BROWSER)
                if (conn.responseCode == 200) {
                    val tmpZip = File(coreDir, "tots-android-multiabi.zip.tmp")
                    conn.inputStream.use { input -> FileOutputStream(tmpZip).use { input.copyTo(it) } }
                    if (tmpZip.length() < 1024) { tmpZip.delete(); continue }
                    val dest = File(coreDir, "libtots.so")
                    if (extractFileFromZip(tmpZip, remoteEntry, dest)) {
                        dest.setExecutable(true, false)
                        // Версия из архива: по ней приложение понимает, что
                        // скачанное ядро новее встроенного в APK.
                        val version = extractTextFromZip(tmpZip, "LATEST.ToTS")
                        try { latestTots.writeText(version.ifEmpty { "latest" }) } catch (_: Exception) {}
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

    private fun downloadFrom(baseUrl: String, dest: File): Boolean {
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
                    if (tmp.length() > 1024) {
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

    fun startCore(
        protocol: String = PROTO_CSQTT,
        peer: String = "",
        password: String = "",
        hashes: String = "",
        args: List<String>? = null,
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
        } else {
            buildCsqttArgs(corePath, protocol, peer, password, hashes)
        }

        // Never start a second core next to a running/orphaned one (port 52230).
        stopCore()
        killStaleCores(context)
        try { Thread.sleep(300) } catch (_: InterruptedException) {}

        return try {
            logsFile.writeText("")
            onLog("[CORE] starting: ${redactCoreArgs(finalArgs).joinToString(" ")}")

            val pb = ProcessBuilder(finalArgs)
            if (protocol.equals(PROTO_CSQTTR, ignoreCase = true)) {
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
            }
            pb.redirectErrorStream(true)
            pb.directory(coreDir)

            val proc = pb.start()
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
                isRunning = false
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
        val settingsFile = File(appDir, "settings.json")
        val settings = if (settingsFile.exists()) {
            try { org.json.JSONObject(settingsFile.readText()) }
            catch (_: Exception) { org.json.JSONObject() }
        } else org.json.JSONObject()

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

    /** buildCsqttArgs: deviceId УБРАН — новое ядро его не принимает. */
    private fun buildCsqttArgs(
        corePath: String,
        protocol: String,
        peer: String,
        password: String,
        hashes: String,
    ): List<String> {
        val settingsFile = File(appDir, "settings.json")
        val settings = if (settingsFile.exists()) {
            try { org.json.JSONObject(settingsFile.readText()) }
            catch (_: Exception) { org.json.JSONObject() }
        } else org.json.JSONObject()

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

        if (protocol.equals(PROTO_CSQTTR, ignoreCase = true)) {
            val authMode = settings.optString("authMode", "manual")
            val autoVk = authMode.equals("autoVk", ignoreCase = true)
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
            if (!autoVk && clean.isNotEmpty()) {
                args.add("--vk")
                args.add(clean.joinToString(","))
            }
            if (autoVk) {
                val token = try {
                    val tokenJson = org.json.JSONObject(File(appDir, "token.json").readText())
                    tokenJson.optString("Token", tokenJson.optString("token", "")).trim()
                } catch (_: Exception) { "" }
                if (token.isNotEmpty()) {
                    args.add("--token")
                    args.add(token)
                }
            }
            val turnHost = settings.optString("turnHost", "")
            if (turnHost.isNotEmpty()) { args.add("--turn"); args.add(turnHost) }
            val turnPort = settings.optString("turnPort", "")
            if (turnPort.isNotEmpty()) { args.add("--port"); args.add(turnPort) }
            if (settings.optBoolean("allowHashRedistribution", false)) {
                args.add("--allow-hash-redistribution")
            }
            if (settings.optBoolean("validateVkHashes", false)) {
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
            "--log-level", "--tun-name", "--mtu"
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
