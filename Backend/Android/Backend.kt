// SPDX-License-Identifier: Apache-2.0
//
// LaLune backend для Android.
//
// Device ID используется только для выбранного ядра CSQTT 2.1.9.
// csqtt:// парсится: csqtt-link (ProcessBuilder) → Lua → нативный.
// SOCKS5 слушает рандомный свободный порт (не 1080).

package com.lalune.lalune

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URL
import java.net.URLDecoder
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.security.MessageDigest
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.CopyOnWriteArrayList
import java.util.zip.ZipFile
import kotlin.concurrent.thread

class Backend(private val context: Context) {

    companion object {
        const val TAG = "LaLune-Backend"
        const val PORT = 1062
        const val TEST_PORT = 1063
        // com.lalune.lalune.test ("LaLune Test") has its own port so it can run
        // next to the original app (1062) without a bind conflict.
        const val LALUNE_TEST_PORT = 1064
        const val HOST = "127.0.0.1"
        const val VERSION = "1.1.15"

        /**
         * Куда пишут те, кто не является бэкендом, но обязан быть виден в
         * «Логах» — скрытый WebView MAX (MaxTurnBridge). Без этого отказ моста
         * оставался только в logcat, а пользователь видел единственную строку
         * «max-turn.json ещё не создан» без причины.
         */
        private var logSink: ((String) -> Unit)? = null

        fun note(line: String) {
            logSink?.invoke(line)
        }

        /** Single source of truth for the loopback API port of a package. */
        fun portFor(packageName: String): Int = when {
            packageName.endsWith(".codextest") -> TEST_PORT
            packageName.endsWith(".test") -> LALUNE_TEST_PORT
            else -> PORT
        }

        const val DEFAULT_WORKERS = 9
        const val MIN_WORKERS = 1
        const val MAX_WORKERS = 127
        const val DEFAULT_AUTO_API_WORKERS = 9
        const val MIN_AUTO_API_WORKERS = 9
        const val MAX_AUTO_API_WORKERS = 27

        const val VK_API_BASE = "https://api.vk.ru/method/"
        const val VK_API_VERSION = "5.199"

        const val REQ_VPN = 101

        const val CORE_PREFIX = "[CORE] "

        const val PROTO_CSQTT = "CSQTT"
        const val PROTO_CSQTT_219 = "CSQTT 2.1.9"
        const val PROTO_CSQTT_251 = "CSQTT 2.5.1"
        const val PROTO_TOTS = "ToTS"
        const val PROTO_SOAR = "Soar"
        const val PROTO_MRTT = "MRTT"

        /** Ключ шифрования ссылок MRTT (AES-256-GCM, как в клиенте MRTT). */
        private const val MRTT_FORMAT_KEY = "mrtt-chiper-key"
        private const val MRTT_MAX_LINK_LEN = 16_384
        private const val MRTT_MAX_SUBSCRIPTION_LEN = 512_000
        private val MRTT_DNS_DOMAIN_RE =
            Regex("([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}")
        private val MRTT_GRANT_RE = Regex("[A-Za-z0-9_-]{43}")
        private val MRTT_DNS_KEY_RE = Regex("[A-Za-z0-9+/=_-]{16,128}")
    }

    private val apiPort = portFor(context.packageName)
    private val appDir = File(context.filesDir, "la-lune").apply { mkdirs() }
    private val configsJson = File(appDir, "configs.json")
    private val settingsFile = File(appDir, "settings.json")
    private val deviceIdFile = File(appDir, "device_id.json")
    private val logsFile = File(appDir, "logs.log")
    private val tokenFile = File(appDir, "token.json")
    private val selectedConfigFile = File(appDir, "selected_config.json")
    private val tilePrefs = context.getSharedPreferences("quick_settings", Context.MODE_PRIVATE)
    private val lastTileProfileKey = "last_selected_config_id"
    private val totsRuntimeFile = File(appDir, "tots_runtime.json")

    private val eventSubscribers = CopyOnWriteArrayList<EventStream>()
    private val logs = CopyOnWriteArrayList<String>()
    private val activeCallIds = CopyOnWriteArrayList<String>()
    private var httpServer: ServerSocket? = null

    @Volatile private var lastStatsAt = 0L
    @Volatile private var lastRx = 0L
    @Volatile private var lastTx = 0L
    private var lastRxRate = 0L
    private var lastTxRate = 0L
    private var lastStatsSession = ""

    @Volatile private var running = false
    private val vpnLifecycle = java.util.concurrent.locks.ReentrantLock()
    // Read and written under vpnLifecycle. A timed-out STOP cannot be allowed
    // to tear down a subsequent ordinary connection.
    private var temporaryCleanupPending = false
    @Volatile private var temporaryMeasurement = false
    @Volatile private var vpnConnected = false
    @Volatile private var vpnState = "disconnected"
    @Volatile private var vpnMessage = ""
    @Volatile private var smarttunnelRunning = false
    @Volatile private var coreDownloading = false

    @Volatile private var vkLoginInProgress = false
    @Volatile private var vkLoginMessage = ""

    // Dion login state
    @Volatile private var dionLoginInProgress = false
    @Volatile private var dionLoginMessage = ""
    private var currentDionFetcher: DionWebViewFetcher? = null

    /** Порт SOCKS5 (0 = не запущен). */
    @Volatile var socks5Port: Int = 0
        private set

    private var activity: Activity? = null
    private var currentVkFetcher: VkWebViewFetcher? = null
    private var coreManager: CoreManager? = null
    private var socks5Server: Socks5Server? = null
    private var luaRuntime: LuaRuntime? = null

    private val mainHandler = Handler(Looper.getMainLooper())

    private val vpnStatusReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (intent?.action == LaLuneVpnService.ACTION_LOG) {
                val line = intent.getStringExtra(LaLuneVpnService.EXTRA_LOG_LINE).orEmpty()
                if (line.isNotBlank()) {
                    if (intent.getBooleanExtra(LaLuneVpnService.EXTRA_LOG_CORE, false)) addCoreLog(line)
                    else addLog(line)
                }
                return
            }
            val connected = intent?.getBooleanExtra(
                LaLuneVpnService.EXTRA_CONNECTED, false
            ) ?: false
            val state = intent?.getStringExtra(LaLuneVpnService.EXTRA_STATE)
                ?: if (connected) "connected" else "disconnected"
            val message = intent?.getStringExtra(LaLuneVpnService.EXTRA_MESSAGE).orEmpty()
            vpnConnected = connected
            vpnState = state
            vpnMessage = message
            emit(
                "status",
                JSONObject()
                    .put("connected", connected)
                    .put("state", state)
                    .put("message", message)
            )
        }
    }

    fun attachActivity(a: Activity) { activity = a }

    fun run() {
        if (running) { Log.w(TAG, "Backend already running"); return }
        running = true
        coreManager = CoreManager(context)
        // A restarted backend must not forget an already running tunnel.
        if (LaLuneVpnService.snapshotConnected) {
            vpnConnected = true
            vpnState = LaLuneVpnService.snapshotState
            vpnMessage = LaLuneVpnService.snapshotMessage
        } else {
            // No tunnel: any core process of this app is an orphan (it would hold
            // port 52230 and server-side streams). Clean up before serving.
            CoreManager.killStaleCores(context)
        }

        ensureDefaults()
        registerVpnReceiver()
        startLuaRuntime()

        CsqttLink.ensureAvailable(context)

        // Мост MAX пишет в общий лог приложения (см. companion.note).
        logSink = { line -> addLog(line) }

        startHttpServer()
        addLog("[BACKEND] LaLune Android backend started on http://$HOST:$apiPort")
    }

    fun stop() {
        running = false
        stopSocks5()
        luaRuntime?.destroy()
        luaRuntime = null
        try { httpServer?.close() } catch (_: Exception) {}
        httpServer = null
        try { unregisterVpnReceiver() } catch (_: Exception) {}
    }

    private fun startLuaRuntime() {
        try {
            luaRuntime = LuaRuntime(
                context = context,
                appDir = appDir,
                settingsProvider = { loadSettings() },
                settingsSetter = { key, value ->
                    val s = loadSettings()
                    s.put(key, value ?: JSONObject.NULL)
                    saveSettings(s)
                },
                logFn = { line -> addLog(line) },
                logsFn = { logs.toList() },
                vkTokenFn = { readVkToken() },
                vpnRunningFn = { vpnConnected && !temporaryMeasurement },
            ).also { it.init() }
        } catch (e: Exception) {
            Log.e(TAG, "[LUA] init failed: ${e.message}", e)
            addLog("[LUA] init failed: ${e.message}")
            luaRuntime = null
        }
    }

    private fun registerVpnReceiver() {
        val filter = IntentFilter().apply {
            addAction(LaLuneVpnService.ACTION_STATUS)
            addAction(LaLuneVpnService.ACTION_LOG)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(vpnStatusReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(vpnStatusReceiver, filter)
        }
    }

    private fun unregisterVpnReceiver() {
        try { context.unregisterReceiver(vpnStatusReceiver) } catch (_: Exception) {}
    }

    // ============================================================
    //  HTTP
    // ============================================================

    /** True once the HTTP socket is bound and accepting connections. */
    @Volatile var httpReady = false
        private set
    /** Non-empty when the HTTP server gave up binding the port. */
    @Volatile var httpError: String = ""
        private set

    private fun startHttpServer() {
        httpReady = false
        httpError = ""
        thread(name = "lalune-http", isDaemon = true) {
            // A previous instance may still be releasing the port after a
            // restart; retry briefly instead of failing silently.
            var server: ServerSocket? = null
            var lastErr = ""
            for (attempt in 1..20) {
                if (!running) return@thread
                try {
                    server = ServerSocket(apiPort, 50, InetAddress.getByName(HOST))
                    break
                } catch (e: Exception) {
                    lastErr = e.message ?: e.javaClass.simpleName
                    if (attempt == 1 || attempt % 5 == 0) {
                        Log.w(TAG, "HTTP bind $HOST:$apiPort attempt $attempt/20 failed: $lastErr")
                    }
                    try { Thread.sleep(250) } catch (_: InterruptedException) { return@thread }
                }
            }
            if (server == null) {
                httpError = lastErr
                Log.e(TAG, "HTTP server failed on $HOST:$apiPort: $lastErr")
                return@thread
            }
            if (!running) {
                try { server.close() } catch (_: Exception) {}
                return@thread
            }
            httpServer = server
            httpReady = true
            Log.i(TAG, "HTTP listening on $HOST:$apiPort (pkg=${context.packageName})")
            while (running) {
                try {
                    val client = server.accept()
                    thread(isDaemon = true) { handleClient(client) }
                } catch (e: Exception) {
                    if (running) Log.e(TAG, "accept: ${e.message}")
                }
            }
            httpReady = false
        }
    }

    private fun handleClient(socket: Socket) {
        try {
            socket.use { s ->
                // Content-Length is a byte count. Read headers and body from
                // one byte stream so UTF-8 text in settings cannot leave the
                // server waiting for phantom characters after the body ends.
                val input = BufferedInputStream(s.getInputStream())
                val output = OutputStreamWriter(s.getOutputStream())

                val requestLine = readHttpLine(input) ?: return
                val parts = requestLine.split(" ")
                if (parts.size < 2) return
                val method = parts[0]
                val pathAndQuery = parts[1]

                val headers = mutableMapOf<String, String>()
                while (true) {
                    val line = readHttpLine(input) ?: break
                    if (line.isEmpty()) break
                    val idx = line.indexOf(':')
                    if (idx > 0) headers[line.substring(0, idx).trim().lowercase()] =
                        line.substring(idx + 1).trim()
                }

                val contentLength = headers["content-length"]?.toIntOrNull() ?: 0
                val body = if (contentLength > 0) {
                    val buf = ByteArray(contentLength)
                    var read = 0
                    while (read < contentLength) {
                        val n = input.read(buf, read, contentLength - read)
                        if (n < 0) break
                        read += n
                    }
                    if (read != contentLength) return
                    String(buf, 0, read, Charsets.UTF_8)
                } else ""

                if (pathAndQuery.startsWith("/events")) { handleSse(s, output); return }
                if (pathAndQuery.startsWith("/logs/stream")) { handleLogsSse(s, output); return }

                val (code, response) = route(method, pathAndQuery, body)
                val bytes = response.toByteArray(Charsets.UTF_8)
                output.write("HTTP/1.1 $code ${statusText(code)}\r\n")
                output.write("Content-Type: application/json; charset=utf-8\r\n")
                output.write("Content-Length: ${bytes.size}\r\n")
                output.write("Access-Control-Allow-Origin: *\r\n")
                output.write("Access-Control-Allow-Methods: GET,POST,PUT,PATCH,DELETE,OPTIONS\r\n")
                output.write("Access-Control-Allow-Headers: *\r\n")
                output.write("Connection: close\r\n\r\n")
                output.write(response)
                output.flush()
            }
        } catch (e: Exception) {
            Log.e(TAG, "handleClient: ${e.message}")
        }
    }

    private fun readHttpLine(input: InputStream): String? {
        val line = ByteArrayOutputStream()
        var receivedByte = false
        while (true) {
            val value = input.read()
            if (value < 0) {
                return if (receivedByte) String(line.toByteArray(), Charsets.ISO_8859_1) else null
            }
            receivedByte = true
            if (value == '\n'.code) return String(line.toByteArray(), Charsets.ISO_8859_1)
            if (value != '\r'.code) line.write(value)
        }
    }

    private fun statusText(code: Int): String = when (code) {
        200 -> "OK"; 400 -> "Bad Request"; 401 -> "Unauthorized"
        403 -> "Forbidden"; 404 -> "Not Found"; 409 -> "Conflict"
        500 -> "Internal Server Error"; 504 -> "Gateway Timeout"
        else -> "OK"
    }

    // ============================================================
    //  Router
    // ============================================================

    @Synchronized
    private fun vpnStats(): JSONObject {
        val session = LaLuneVpnService.snapshotSessionId
        val rx = LaLuneVpnService.tunRxBytes.get()
        val tx = LaLuneVpnService.tunTxBytes.get()
        val now = android.os.SystemClock.elapsedRealtime()
        val elapsed = now - lastStatsAt
        val stable = session.isNotEmpty() && session == LaLuneVpnService.snapshotSessionId
        if (!stable || session != lastStatsSession || rx < lastRx || tx < lastTx) {
            lastRxRate = 0L
            lastTxRate = 0L
            lastStatsAt = now
            lastRx = rx
            lastTx = tx
            lastStatsSession = if (stable) session else ""
        } else if (elapsed >= 500) {
            lastRxRate = (rx - lastRx) * 1000 / elapsed
            lastTxRate = (tx - lastTx) * 1000 / elapsed
            lastStatsAt = now
            lastRx = rx
            lastTx = tx
        }
        val workers = LaLuneVpnService.snapshotTotsWorkers
        return JSONObject().apply {
            put("rxBytes", if (stable) rx else 0L)
            put("txBytes", if (stable) tx else 0L)
            put("sessionId", if (stable) session else "")
            put("rxRate", lastRxRate)
            put("txRate", lastTxRate)
            put("activeSessions", if (vpnConnected) LaLuneVpnService.snapshotActiveSessions else 0)
            put("workers", workers.active)
            put("workersTarget", workers.target)
            put("workersVkWorkspace", workers.workspace)
            put("workersMax", workers.max)
            put("socks5Port", socks5Port)
        }
    }

    private fun route(method: String, rawPath: String, body: String): Pair<Int, String> {
        val qIdx = rawPath.indexOf('?')
        val path = if (qIdx >= 0) rawPath.substring(0, qIdx) else rawPath
        val query = if (qIdx >= 0) rawPath.substring(qIdx + 1) else ""

        if (method == "OPTIONS") return 200 to "{}"

        try {
            return when {
                path == "/ping" && method == "GET" -> 200 to jsonOk(
                    "ok" to true, "version" to VERSION, "os" to "android",
                    "arch" to android.os.Build.SUPPORTED_ABIS.firstOrNull().orEmpty(),
                    "hostname" to android.os.Build.MODEL,
                    "platform" to "android",
                    "package" to context.packageName,
                    "uptime" to 0,
                    "socks5Port" to socks5Port
                )
                path == "/version" && method == "GET" -> 200 to jsonOk(
                    "api" to 1, "backend" to VERSION,
                    "core" to (coreManager?.readLatest() ?: ""), "ui" to VERSION
                )
                path == "/shutdown" && method == "POST" -> { stop(); 200 to jsonOk("ok" to true) }

                path == "/configs" && method == "GET" -> 200 to loadConfigs().toString()
                path == "/configs/parse" && method == "POST" -> {
                    val b = JSONObject(body)
                    val link = b.optString("link", "")
                    val protocol = b.optString("protocol", PROTO_CSQTT)
                    Log.i(TAG, "[API] POST /configs/parse link_len=${link.length} protocol=$protocol")
                    val parsed = parseLink(link, protocol)
                    Log.i(TAG, "[API] /configs/parse OK: peer=${LogRedactor.safePeer(parsed.optString("peer"))}")
                    200 to parsed.toString()
                }
                path == "/configs/selected" && method == "GET" -> {
                    val sel = readSelectedConfig()
                    if (sel != null) 200 to sel.toString() else 200 to "{}"
                }
                path == "/configs/selected" && method == "PUT" -> {
                    val b = JSONObject(body)
                    if (b.has("id")) {
                        val c = findConfig(b.getLong("id"))
                        if (c != null) { writeSelectedConfig(c); 200 to jsonOk("ok" to true) }
                        else 404 to jsonErr("config not found")
                    } else { clearSelectedConfig(); 200 to jsonOk("ok" to true) }
                }
                path == "/configs" && method == "POST" -> createConfig(body)
                path.startsWith("/configs/") && method == "GET" && path != "/configs/selected" -> {
                    val id = path.removePrefix("/configs/").toLongOrNull() ?: 0L
                    val c = findConfig(id)
                    if (c != null) 200 to c.toString() else 404 to jsonErr("not found")
                }
                path.startsWith("/configs/") && method == "PUT" && path != "/configs/selected" -> {
                    val id = path.removePrefix("/configs/").toLongOrNull() ?: 0L
                    updateConfig(id, body)
                }
                path.startsWith("/configs/") && method == "DELETE" && path != "/configs/selected" -> {
                    val id = path.removePrefix("/configs/").toLongOrNull() ?: 0L
                    deleteConfig(id)
                }

                path == "/apps/installed" && method == "GET" -> {
                    val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                    val activities = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        context.packageManager.queryIntentActivities(
                            launcherIntent,
                            android.content.pm.PackageManager.ResolveInfoFlags.of(0)
                        )
                    } else {
                        @Suppress("DEPRECATION")
                        context.packageManager.queryIntentActivities(launcherIntent, 0)
                    }
                    val apps = JSONArray()
                    activities
                        .mapNotNull { info ->
                            val packageName = info.activityInfo?.packageName ?: return@mapNotNull null
                            val label = info.loadLabel(context.packageManager)?.toString() ?: packageName
                            JSONObject().put("packageName", packageName).put("label", label)
                        }
                        .distinctBy { it.optString("packageName") }
                        .sortedBy { it.optString("label").lowercase(Locale.ROOT) }
                        .forEach { apps.put(it) }
                    200 to apps.toString()
                }
                path == "/device/id" && method == "GET" -> 200 to JSONObject().put("deviceId", ensureDeviceId()).toString()
                path == "/device/id/regenerate" && method == "POST" -> {
                    val id = java.util.UUID.randomUUID().toString()
                    writeDeviceId(id)
                    val settings = loadSettings().put("deviceId", id)
                    saveSettings(settings)
                    200 to JSONObject().put("deviceId", id).toString()
                }
                path == "/settings" && method == "GET" -> 200 to loadSettings().put("dns_supported_types", JSONArray(listOf("dns") + if (LaluneDns.available) DnsProfile.encryptedModes else emptyList<String>()))
                    .put("dns_supported_protocols", JSONArray(dnsProtocols)).toString()
                path == "/settings" && method == "PUT" -> replaceSettings(body)
                path == "/settings" && method == "PATCH" -> patchSettings(body)
                path == "/settings/reset" && method == "POST" -> {
                    saveSettings(defaultSettings()); 200 to jsonOk("ok" to true)
                }
                path.startsWith("/settings-for/") && method == "GET" -> {
                    val proto = path.removePrefix("/settings-for/")
                    200 to settingsForProto(proto).toString()
                }
                path.startsWith("/settings/") && method == "GET" -> {
                    val key = path.removePrefix("/settings/")
                    val s = loadSettings()
                    if (s.has(key)) 200 to s.get(key).toString() else 404 to jsonErr("key not found")
                }
                path.startsWith("/settings/") && method == "PUT" -> {
                    val key = path.removePrefix("/settings/")
                    val s = loadSettings()
                    s.put(key, JSONObject("{\"v\":$body}").get("v"))
                    saveSettings(s); 200 to jsonOk("ok" to true)
                }

                path == "/device/info" && method == "GET" -> 200 to jsonOk(
                    "os" to "android", "arch" to android.os.Build.SUPPORTED_ABIS.firstOrNull().orEmpty(),
                    "hostname" to android.os.Build.MODEL,
                    "deviceId" to ensureDeviceId(),
                    "cores" to Runtime.getRuntime().availableProcessors(),
                    "totalMemMb" to 0
                )

                path == "/vpn/connect" && method == "POST" -> withVpnLifecycle { vpnConnect(body) }
                path == "/vpn/disconnect" && method == "POST" -> withVpnLifecycle(allowCleanup = true) { vpnDisconnect() }
                path == "/vpn/measure" && method == "POST" -> withVpnLifecycle { vpnMeasure(body) }
                path == "/vpn/status" && method == "GET" -> {
                    val status = vpnStats().apply {
                        put("state", vpnState)
                        put("connected", vpnConnected)
                        put("uptimeSec", 0)
                        put("configId", LaLuneVpnService.snapshotConfigId)
                        put("message", vpnMessage)
                        put("since", "")
                    }
                    200 to status.toString()
                }
                path == "/vpn/reconnect" && method == "POST" -> withVpnLifecycle {
                    vpnDisconnect(); Thread.sleep(300); vpnConnect("{}")
                }
                path == "/vpn/stats" && method == "GET" -> 200 to vpnStats().toString()
                path == "/vpn/tunconf" && method == "GET" -> 200 to "{}"

                path == "/logs" && method == "GET" ->
                    200 to JSONArray(filterLogs(logs.toList(), queryParam(query, "source"))).toString()
                path == "/logs/tail" && method == "GET" -> {
                    val n = queryParam(query, "lines")?.toIntOrNull() ?: 100
                    val filtered = filterLogs(logs.toList(), queryParam(query, "source"))
                    val start = (filtered.size - n).coerceAtLeast(0)
                    val tail = if (start < filtered.size) filtered.subList(start, filtered.size) else emptyList()
                    200 to JSONArray(tail).toString()
                }
                path == "/logs" && method == "DELETE" -> {
                    // Also truncate the core log file: otherwise the history is
                    // read back from logs.log on the next refresh.
                    logs.clear()
                    try { logsFile.writeText("") } catch (_: Exception) {}
                    200 to jsonOk("ok" to true)
                }
                path == "/logs/export" && method == "GET" ->
                    200 to filterLogs(logs.toList(), queryParam(query, "source")).joinToString("\n")

                path == "/core/protocols" && method == "GET" -> 200 to protocolsJson().toString()

                path.startsWith("/core/") && method == "GET" -> routeCore(method, path.removePrefix("/core/"))
                path.startsWith("/core/") && method == "POST" -> routeCore(method, path.removePrefix("/core/"))
                path.startsWith("/core/") && method == "DELETE" -> routeCore(method, path.removePrefix("/core/"))

                path == "/update/check" && method == "GET" -> 200 to jsonOk(
                    "hasUpdate" to false, "remoteTag" to "", "localVersion" to VERSION
                )
                path == "/update/url" && method == "GET" -> 200 to jsonOk(
                    "url" to "https://github.com/Endlad2/LaLune/releases/latest"
                )

                path == "/vk/token/state" && method == "GET" -> 200 to readVkState().toString()
                path == "/vk/token/login" && method == "POST" -> vkLogin()
                path == "/vk/token/submit" && method == "POST" -> {
                    val b = JSONObject(body)
                    val token = b.optString("token", "")
                    if (token.isEmpty()) 400 to jsonErr("token empty")
                    else { saveVkToken(token); 200 to jsonOk("ok" to true) }
                }
                path == "/vk/token/validate" && method == "GET" -> 200 to jsonOk(
                    "valid" to (readVkToken() != null), "message" to ""
                )
                path == "/vk/token/raw" && method == "GET" -> {
                    val token = readVkToken() ?: ""
                    200 to jsonOk("token" to token)
                }
                path == "/vk/token/fetch/cancel" && method == "POST" -> {
                    mainHandler.post { currentVkFetcher?.cancel() }
                    200 to jsonOk("ok" to true)
                }
                path == "/vk/token" && method == "DELETE" -> {
                    tokenFile.delete(); 200 to jsonOk("ok" to true)
                }

                // Dion auth endpoints
                path == "/dion/auth/state" && method == "GET" -> 200 to readDionState().toString()
                path == "/dion/auth/login" && method == "POST" -> dionLogin(body)
                path == "/dion/auth/cancel" && method == "POST" -> {
                    mainHandler.post { currentDionFetcher?.cancel() }
                    200 to jsonOk("ok" to true)
                }
                path == "/dion/auth/logout" && method == "POST" -> {
                    // Clear Dion session
                    val dionSessionFile = File(appDir, "dion-session.json")
                    dionSessionFile.delete()
                    200 to jsonOk("ok" to true)
                }

                path == "/vk/calls/start" && method == "POST" -> vkCallsStart(body)
                path == "/vk/calls/stop" && method == "POST" -> {
                    val b = JSONObject(body); val arr = b.optJSONArray("callIds") ?: JSONArray()
                    activeCallIds.removeAll { id ->
                        var removed = false
                        for (i in 0 until arr.length()) if (arr.getString(i) == id) { removed = true; break }
                        removed
                    }
                    200 to jsonOk("finished" to arr.length())
                }
                path == "/vk/calls/stop-all" && method == "POST" -> {
                    val n = activeCallIds.size; activeCallIds.clear()
                    200 to jsonOk("finished" to n)
                }
                path == "/vk/calls/active" && method == "GET" ->
                    200 to jsonOk("callIds" to JSONArray(activeCallIds.toList()))

                path == "/smarttunnel/status" && method == "GET" ->
                    200 to jsonOk(
                        "running" to smarttunnelRunning,
                        "luaAvailable" to (luaRuntime != null),
                        "csqttLinkAvailable" to (CsqttLink.ensureAvailable(context) != null),
                    )
                path == "/smarttunnel/start" && method == "POST" -> {
                    smarttunnelRunning = true
                    luaRuntime?.smarttunnelRunning = true
                    luaRuntime?.onConnect()
                    200 to jsonOk("ok" to true)
                }
                path == "/smarttunnel/stop" && method == "POST" -> {
                    smarttunnelRunning = false
                    luaRuntime?.smarttunnelRunning = false
                    luaRuntime?.onDisconnect()
                    200 to jsonOk("ok" to true)
                }
                path == "/smarttunnel/reload" && method == "POST" -> {
                    luaRuntime?.destroy()
                    startLuaRuntime()
                    200 to jsonOk("ok" to true, "luaAvailable" to (luaRuntime != null))
                }
                path == "/smarttunnel/logs" && method == "GET" -> {
                    val filtered = logs.filter {
                        it.startsWith("[SMART-TUNNEL]") || it.startsWith("[LUA]") ||
                            it.startsWith("[CSQTT-LINK]")
                    }
                    200 to JSONArray(filtered).toString()
                }
                path == "/smarttunnel/args" && method == "GET" -> 200 to "[]"
                path == "/smarttunnel/args" && method == "PUT" -> 200 to jsonOk("ok" to true)

                path == "/platform/capabilities" && method == "GET" -> 200 to jsonOk(
                    "canShowWebView" to true, "canRunTun" to true,
                    "canAutoUpdate" to false, "canSendNotifications" to true,
                    "canOpenExternalUrl" to true,
                    "os" to "android", "platform" to "mobile",
                    "socks5Port" to socks5Port
                )
                path == "/platform/open-url" && method == "POST" -> 200 to jsonOk("ok" to true)
                path == "/platform/notify" && method == "POST" -> 200 to jsonOk("ok" to true)
                path == "/platform/open-path" && method == "POST" -> 200 to jsonOk("ok" to true)
                path == "/platform/share" && method == "POST" -> 200 to jsonOk("ok" to true)

                path == "/debug/state" && method == "GET" -> 200 to jsonOk(
                    "logCount" to logs.size, "appDir" to appDir.absolutePath,
                    "vpnConnected" to vpnConnected,
                    "luaAvailable" to (luaRuntime != null),
                    "csqttLinkAvailable" to (CsqttLink.ensureAvailable(context) != null),
                    "socks5Port" to socks5Port,
                )
                path == "/debug/echo" && method == "POST" -> 200 to body
                path == "/debug/config" && method == "GET" -> 200 to jsonOk(
                    "appDir" to appDir.absolutePath,
                    "configsPath" to configsJson.absolutePath,
                    "settingsPath" to settingsFile.absolutePath,
                    "logsPath" to logsFile.absolutePath,
                    "tokenPath" to tokenFile.absolutePath,
                    "luaAvailable" to (luaRuntime != null),
                    "csqttLinkAvailable" to (CsqttLink.ensureAvailable(context) != null),
                )
                path == "/debug/reload-config" && method == "POST" -> 200 to jsonOk("ok" to true)
                path == "/debug/lua" && method == "GET" -> 200 to jsonOk(
                    "available" to (luaRuntime != null),
                    "smarttunnelRunning" to smarttunnelRunning,
                    "csqttLinkAvailable" to (CsqttLink.ensureAvailable(context) != null),
                )

                else -> 404 to jsonErr("route not found: $method $path")
            }
        } catch (e: org.json.JSONException) {
            // org.json messages embed the whole request body (may hold links/tokens).
            Log.w(TAG, "$method $path: malformed JSON (${body.length} bytes)")
            return 400 to jsonErr("bad json")
        } catch (e: Exception) {
            Log.e(TAG, "route error: ${e.javaClass.simpleName} on $method $path")
            return 500 to jsonErr("internal error")
        }
    }

    private fun protocolsJson(): JSONArray = JSONArray().apply {
        put(JSONObject().apply {
            put("id", "CSQTT 2.1.9")
            put("displayName", "CSQTT 2.1.9")
            put("repo", "Endlad2/csqtt-core")
            put("realtime", true)
            put("description", "Plain links; pinned release 2026.09.17.17.36")
            put("coreAsset", coreManager?.getCoreName("CSQTT 2.1.9") ?: "")
        })
        put(JSONObject().apply {
            put("id", "CSQTT 2.5.1")
            put("displayName", "CSQTT 2.5.1 ⚠")
            put("repo", "Endlad2/csqtt-core")
            put("realtime", true)
            put("description", "Latest CSQTT core; DTLS compatibility warning")
            put("coreAsset", coreManager?.getCoreName(PROTO_CSQTT) ?: "")
        })
        put(JSONObject().apply {
            put("id", CoreManager.PROTO_CSQTTR)
            put("displayName", "CSQTTR")
            put("repo", "Endlad2/csqttr-core")
            put("realtime", true)
            put("description", "CSQTTR 2.5.2")
            put("coreAsset", coreManager?.getCoreName(CoreManager.PROTO_CSQTTR) ?: "")
        })
        put(JSONObject().apply {
            put("id", CoreManager.PROTO_ROVS)
            put("displayName", "RoVS")
            put("repo", "Endlad2/RoVS")
            put("realtime", true)
            put("description", "RoVS")
            put("coreAsset", coreManager?.getCoreName(CoreManager.PROTO_ROVS) ?: "")
        })
        put(JSONObject().apply {
            put("id", PROTO_TOTS)
            put("displayName", "ToTS")
            put("repo", "Endlad2/ToTS")
            put("realtime", true)
            put("description", "Multi-provider ToTS tunnel")
            put("coreAsset", coreManager?.getCoreName(PROTO_TOTS) ?: "")
        })
        put(JSONObject().apply {
            put("id", PROTO_SOAR)
            put("displayName", "Soar")
            put("repo", "getlantern/soar-rs")
            put("realtime", false)
            put("description", "DNS-туннель для TCP")
            put("coreAsset", "embedded")
        })
        put(JSONObject().apply {
            put("id", CoreManager.PROTO_JOREY)
            put("displayName", "Jorey")
            put("repo", "Endlad2/Jorey")
            put("realtime", false)
            put("description", "TCP-туннель через TLS")
            put("coreAsset", coreManager?.getCoreName(CoreManager.PROTO_JOREY) ?: "")
        })
    }

    private fun retiredProtocol(protocol: String): Boolean =
        protocol.trim().lowercase(Locale.ROOT) in setOf(
            "wdtt", "wdtto", "wdttor", "wdttor (wdtt)", "mrtt", "mrtt (turn vk/max)"
        )

    private fun routeCore(method: String, rest: String): Pair<Int, String> {
        val slash = rest.indexOf('/')
        val protoRaw = if (slash > 0) rest.substring(0, slash) else rest
        val proto = URLDecoder.decode(protoRaw, "UTF-8")
        if (retiredProtocol(proto)) return 400 to jsonErr("Этот протокол больше не поддерживается")
        val tail = if (slash > 0) rest.substring(slash + 1) else ""

        val cm = coreManager ?: return 500 to jsonErr("coreManager not ready")

        return when {
            tail == "version" && method == "GET" ->
                200 to jsonOk("version" to cm.readLatest(proto))
            tail == "latest" && method == "GET" ->
                200 to jsonOk("version" to (cm.fetchLatestVersion(proto) ?: ""))
            tail == "check" && method == "GET" -> {
                val local = cm.readLatest(proto)
                val remote = cm.fetchLatestVersion(proto) ?: ""
                200 to jsonOk(
                    "hasUpdate" to (remote.isNotEmpty() && remote != local),
                    "local" to local, "remote" to remote
                )
            }
            tail == "download" && method == "POST" -> {
                if (coreDownloading) 409 to jsonErr("already downloading")
                else {
                    coreDownloading = true
                    thread { try { cm.downloadCore(proto) } finally { coreDownloading = false } }
                    200 to jsonOk("ok" to true, "async" to true)
                }
            }
            tail == "download/sync" && method == "POST" -> {
                val ok = cm.downloadCore(proto)
                if (ok) 200 to jsonOk("ok" to true) else 500 to jsonErr("download failed")
            }
            tail == "path" && method == "GET" ->
                200 to jsonOk("path" to (cm.getCorePath(proto) ?: ""))
            tail == "" && method == "DELETE" -> {
                cm.getCorePath(proto)?.let { File(it).delete() }
                200 to jsonOk("ok" to true)
            }
            proto == "version" && tail == "" && method == "GET" ->
                200 to jsonOk("version" to cm.readLatest(PROTO_CSQTT))
            proto == "latest" && tail == "" && method == "GET" ->
                200 to jsonOk("version" to (cm.fetchLatestVersion(PROTO_CSQTT) ?: ""))
            proto == "check" && tail == "" && method == "GET" -> {
                val local = cm.readLatest(PROTO_CSQTT)
                val remote = cm.fetchLatestVersion(PROTO_CSQTT) ?: ""
                200 to jsonOk(
                    "hasUpdate" to (remote.isNotEmpty() && remote != local),
                    "local" to local, "remote" to remote
                )
            }
            proto == "path" && tail == "" && method == "GET" ->
                200 to jsonOk("path" to (cm.getCorePath(PROTO_CSQTT) ?: ""))
            proto == "download" && tail == "" && method == "POST" -> {
                if (coreDownloading) 409 to jsonErr("already downloading")
                else {
                    coreDownloading = true
                    thread { try { cm.downloadCore(PROTO_CSQTT) } finally { coreDownloading = false } }
                    200 to jsonOk("ok" to true, "async" to true)
                }
            }
            proto == "download/sync" && tail == "" && method == "POST" -> {
                val ok = cm.downloadCore(PROTO_CSQTT)
                if (ok) 200 to jsonOk("ok" to true) else 500 to jsonErr("download failed")
            }
            else -> 404 to jsonErr("core route not found: $method /core/$rest")
        }
    }

    private fun filterLogs(all: List<String>, source: String?): List<String> {
        return when (source) {
            "core" -> all.filter { it.startsWith(CORE_PREFIX) }
            "backend" -> all.filter { !it.startsWith(CORE_PREFIX) }
            else -> all
        }
    }

    private fun settingsForProto(proto: String): JSONObject {
        val upper = proto.uppercase()
        if (upper == "ROVS") return JSONObject().put("protocol", CoreManager.PROTO_ROVS)
            .put("keys", JSONArray(listOf("rovsSettings")))
            .put("linkPlaceholder", "rovs://connect?v=2&host=...&peer=...&password=...")
        return if (
            upper == PROTO_CSQTT.uppercase() ||
            upper == PROTO_CSQTT_219.uppercase() ||
            upper == PROTO_CSQTT_251.uppercase() ||
            upper == CoreManager.PROTO_CSQTTR.uppercase()
        ) {
            JSONObject().apply {
                put("protocol", when {
                    upper == PROTO_CSQTT_219.uppercase() -> PROTO_CSQTT_219
                    upper == PROTO_CSQTT_251.uppercase() -> PROTO_CSQTT_251
                    upper == CoreManager.PROTO_CSQTTR.uppercase() -> CoreManager.PROTO_CSQTTR
                    else -> PROTO_CSQTT
                })
                val keys = JSONArray(listOf(
                    "peer", "vkHashes", "password", "workers", "autoApiWorkers",
                    "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds",
                    "captchaMode", "vkAuthMode", "turnTransport",
                    "allowHashRedistribution", "validateVkHashes",
                    "shareVpn", "showCoreLogs"
                ))
                if (upper == PROTO_CSQTT_219.uppercase()) keys.put("deviceId")
                put("keys", keys)
                put("linkPlaceholder",
                    "csqtt://connect?v=2&host=...&peer=...&password=...&hashes=h1+h2")
            }
        } else if (upper == PROTO_TOTS.uppercase()) {
            JSONObject().apply {
                put("protocol", PROTO_TOTS)
                put("keys", JSONArray(listOf(
                    "totsWorkers", "autoApiWorkers", "totsMtu", "totsRelayOnly",
                    "totsVkEnabled", "totsJazzEnabled", "totsYaDocsEnabled",
                    "totsMailDocsEnabled", "totsCupsEnabled", "totsWbChatEnabled",
                    "totsMaxEnabled", "totsVkWorkspaceEnabled", "totsVkWorkspacePercent",
                    "totsDionEnabled", "totsDionPercent", "totsDionUseSrtp", "totsDionCustomTurn",
                    "totsVkPercent", "totsJazzPercent", "totsYaDocsPercent",
                    "totsMailDocsPercent", "totsCupsPercent", "totsWbChatPercent",
                    "totsMaxPercent",
                    "totsVkAuthMode", "totsVkCallLinks",
                    "totsJazzRoomName", "totsJazzRandomName",
                    "totsJazzData", "totsYaDocsData", "totsMailDocsData", "totsCupsData",
                    "shareVpn", "showCoreLogs"
                )))
                put("linkPlaceholder", "tots://eyJ2ZXJzaW9uIjoxLC4uLn0")
            }
        } else if (upper == CoreManager.PROTO_WDTT.uppercase()) {
            JSONObject().apply {
                put("protocol", CoreManager.PROTO_WDTT)
                put("keys", JSONArray(listOf(
                    "wdttWorkers", "wdttObfs", "wdttVkAuthMode", "wdttLocalPort",
                    "wdttDeviceId", "autoApiWorkers", "vkAuthMode",
                    "shareVpn", "showCoreLogs"
                )))
                put("linkPlaceholder", "wdtt://host:56000:56001:9000:пароль:хеш1,хеш2")
            }
        } else if (upper == PROTO_MRTT.uppercase()) {
            JSONObject().apply {
                put("protocol", PROTO_MRTT)
                put("keys", JSONArray(listOf(
                    "mrttWorkers", "mrttObfs", "mrttTurnTransport", "mrttGoDns",
                    "mrttCaptchaMode", "mrttDeviceId", "mrttNotls", "mrttNativeSrtp",
                    "mrttTurnHosts", "mrttMaxEnabled", "mrttBindingProvider",
                    "shareVpn", "showCoreLogs"
                )))
                put("linkPlaceholder", "mrtt://<base64url>")
            }
        } else {
            JSONObject().apply {
                put("protocol", proto)
                put("keys", JSONArray())
                put("linkPlaceholder", "")
            }
        }
    }

    private inner class EventStream(val writer: OutputStreamWriter) {
        fun send(data: String) {
            try { writer.write("data: $data\n\n"); writer.flush() } catch (_: Exception) {}
        }
    }

    private fun handleSse(socket: Socket, output: OutputStreamWriter) {
        try {
            output.write("HTTP/1.1 200 OK\r\n")
            output.write("Content-Type: text/event-stream\r\n")
            output.write("Cache-Control: no-cache\r\nConnection: keep-alive\r\n")
            output.write("Access-Control-Allow-Origin: *\r\n\r\n")
            output.flush()
            val stream = EventStream(output)
            eventSubscribers.add(stream)
            while (running && !socket.isClosed) {
                try { Thread.sleep(15_000); stream.send("""{"type":"ping"}""") }
                catch (_: Exception) { break }
            }
            eventSubscribers.remove(stream)
        } catch (e: Exception) { Log.e(TAG, "SSE: ${e.message}") }
    }

    private fun handleLogsSse(socket: Socket, output: OutputStreamWriter) {
        try {
            output.write("HTTP/1.1 200 OK\r\n")
            output.write("Content-Type: text/event-stream\r\n")
            output.write("Cache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n")
            output.flush()
            val stream = EventStream(output)
            eventSubscribers.add(stream)
            while (running && !socket.isClosed) {
                try { Thread.sleep(15_000) } catch (_: Exception) { break }
            }
            eventSubscribers.remove(stream)
        } catch (_: Exception) {}
    }

    private fun emit(type: String, payload: JSONObject) {
        val event = JSONObject().apply {
            put("type", type)
            payload.keys().forEach { k -> put(k, payload.get(k)) }
        }.toString()
        eventSubscribers.forEach { it.send(event) }
    }

    private fun addLog(raw: String) {
        val line = LogRedactor.redact(raw)
        // Строки моста MAX приходят сюда же, чтобы «Логи» показывали одну
        // последовательность: что просили у MAX и на каком шаге отказало.
        Log.d(TAG, line)
        logs.add(line)
        if (logs.size > 2000) logs.removeAt(0)
        try { logsFile.appendText(line + "\n") } catch (_: Exception) {}
        emit("log", JSONObject().put("line", line).put("ts", System.currentTimeMillis() / 1000))
        luaRuntime?.onLog(line)
    }

    private fun addCoreLog(raw: String) {
        val line = LogRedactor.redact(raw)
        Log.d(TAG, "[core] $line")
        val tagged = CORE_PREFIX + line
        logs.add(tagged)
        if (logs.size > 2000) logs.removeAt(0)
        emit("log", JSONObject().put("line", tagged).put("ts", System.currentTimeMillis() / 1000))
        luaRuntime?.onLog(tagged)
    }

    private fun ensureDefaults() {
        val deviceId = ensureDeviceId()
        if (!settingsFile.exists()) saveSettings(defaultSettings())
        else {
            val settings = try { JSONObject(settingsFile.readText()) } catch (_: Exception) { defaultSettings() }
            settings.put("deviceId", deviceId)
            // Новые настройки MRTT появляются и у уже установленных приложений:
            // иначе экран настроек не увидит ключи до первого сохранения.
            val mrttDefaults = defaultMrttSettings()
            mrttDefaults.keys().forEach { key ->
                if (!settings.has(key)) settings.put(key, mrttDefaults.get(key))
            }
            saveSettings(settings)
        }
        if (!configsJson.exists()) configsJson.writeText("[]")
        if (!logsFile.exists()) logsFile.writeText("")
    }

    /** Значения MRTT по умолчанию (совпадают с дефолтами ядра и клиента MRTT). */
    private fun defaultMrttSettings(): JSONObject = JSONObject().apply {
        put("mrttWorkers", 9)
        put("mrttObfs", "audio")
        put("mrttTurnTransport", "udp")
        put("mrttGoDns", "yandex")
        put("mrttCaptchaMode", "auto")
        put("mrttDeviceId", "")
        put("mrttNotls", false)
        put("mrttNativeSrtp", "auto")
        put("mrttTurnHosts", "")
        put("mrttMaxEnabled", false)
        put("mrttBindingProvider", "")
    }

    /** Stable UUIDv4 in app-private files; migrates a valid legacy settings ID. */
    private fun ensureDeviceId(): String {
        fun canonicalUuid(raw: String?): String? = try {
            if (raw.isNullOrBlank()) null else {
                val value = raw.trim()
                val expanded = if (value.matches(Regex("[0-9a-fA-F]{32}"))) {
                    "${value.substring(0, 8)}-${value.substring(8, 12)}-${value.substring(12, 16)}-${value.substring(16, 20)}-${value.substring(20)}"
                } else value
                java.util.UUID.fromString(expanded).let { uuid -> if (uuid.version() == 4) uuid.toString() else null }
            }
        } catch (_: Exception) { null }

        val fromFile = try {
            if (deviceIdFile.exists()) canonicalUuid(JSONObject(deviceIdFile.readText()).optString("deviceId"))
            else null
        } catch (_: Exception) { null }
        val fromSettings = try {
            if (settingsFile.exists()) canonicalUuid(JSONObject(settingsFile.readText()).optString("deviceId"))
            else null
        } catch (_: Exception) { null }
        val id = fromFile ?: fromSettings ?: java.util.UUID.randomUUID().toString()
        writeDeviceId(id)
        return id
    }

    private fun writeDeviceId(id: String) {
        val parent = deviceIdFile.parentFile ?: return
        parent.mkdirs()
        val tmp = File(parent, deviceIdFile.name + ".tmp")
        tmp.writeText(JSONObject().put("deviceId", id).toString(2))
        if (deviceIdFile.exists()) deviceIdFile.delete()
        if (!tmp.renameTo(deviceIdFile)) {
            tmp.copyTo(deviceIdFile, overwrite = true)
            tmp.delete()
        }
    }

    private fun defaultSettings(): JSONObject = JSONObject().apply {
        put("peer", "")
        put("vkHashes", "")
        put("vkJsToken", "")
        put("deviceId", ensureDeviceId())
        put("workers", DEFAULT_WORKERS)
        put("autoApiWorkers", DEFAULT_AUTO_API_WORKERS)
        put("password", "")
        put("obfs", "video")
        put("fingerprint", "firefox")
        put("clientIds", "8202606,6287487")
        put("authMode", "manual")
        put("externalHashesUrl", "")
        put("turnTransport", "udp")
        put("turnHost", "")
        put("turnPort", "")
        put("captchaMode", "auto")
        put("vkAuthMode", "vkcalls")
        put("allowHashRedistribution", false)
        put("validateVkHashes", false)
        put("pfClientIp", "10.10.10.2")
        put("pfAuthService", "")
        put("pfIpcSocket", "")
        put("pfTunFdSock", "")
        put("pfPacketSock", "")
        put("pfExitProfiles", "")
        put("pfExitStats", "")
        put("pfExitCookies", "")
        put("pfRelayUrl", "")
        put("pfRelayToken", "")
        put("pfRelayUser", 0)
        put("pfRelaySession", "")
        put("pfMaxToken", "")
        put("pfMaxUid", "")
        put("totsWorkers", 1)
        put("totsMtu", 1200)
        put("totsRelayOnly", false)
        put("totsVkEnabled", true)
        put("totsJazzEnabled", true)
        put("totsYaDocsEnabled", true)
        put("totsMailDocsEnabled", true)
        put("totsCupsEnabled", true)
        put("totsWbChatEnabled", true)
        put("totsMaxEnabled", true)
        put("totsVkPercent", 100)
        put("totsJazzPercent", 0)
        put("totsYaDocsPercent", 0)
        put("totsMailDocsPercent", 0)
        put("totsCupsPercent", 0)
        put("totsWbChatPercent", 100)
        put("totsMaxPercent", 100)
        put("totsVkAuthMode", "manual")
        put("totsVkCallLinks", "")
        put("totsVkWorkspaceEnabled", true)
        put("totsVkWorkspacePercent", 100)
        put("totsJazzRoomName", "")
        put("totsJazzRandomName", true)
        put("totsJazzData", "")
        put("totsYaDocsData", "")
        put("totsMailDocsData", "")
        put("totsCupsData", "")
        val mrtt = defaultMrttSettings()
        mrtt.keys().forEach { key -> put(key, mrtt.get(key)) }
        put("enableSmartTunnel", false)
        put(LaLuneVpnService.SETTING_AUTO_SLEEP, true)
        put("showCoreLogs", false)
        put("shareVpn", false)
    }

    private fun loadSettings(): JSONObject = try {
        val settings = if (settingsFile.exists()) JSONObject(settingsFile.readText()) else defaultSettings()
        settings.put("deviceId", ensureDeviceId())
        val sleepKey = LaLuneVpnService.SETTING_AUTO_SLEEP
        settings.put(sleepKey, settings.optBoolean(sleepKey, true))
        settings
    } catch (_: Exception) { defaultSettings().put("deviceId", ensureDeviceId()) }

    private fun saveSettings(s: JSONObject) {
        val w = s.optInt("workers", DEFAULT_WORKERS).coerceIn(MIN_WORKERS, MAX_WORKERS)
        val aw = s.optInt("autoApiWorkers", DEFAULT_AUTO_API_WORKERS)
            .coerceIn(MIN_AUTO_API_WORKERS, MAX_AUTO_API_WORKERS)
        s.put("workers", w)
        s.put("autoApiWorkers", aw)
        s.put("totsWorkers", s.optInt("totsWorkers", 1).coerceIn(1, 256))
        s.put("totsMtu", s.optInt("totsMtu", 1200).coerceIn(576, 1400))
        listOf("totsVkWorkspacePercent", "totsVkPercent", "totsJazzPercent", "totsYaDocsPercent", "totsMailDocsPercent", "totsCupsPercent", "totsWbChatPercent", "totsMaxPercent").forEach { key ->
            s.put(key, s.optInt(key, if (key == "totsVkWorkspacePercent" || key == "totsVkPercent" || key == "totsWbChatPercent" || key == "totsMaxPercent") 100 else 0).coerceIn(0, 100))
        }
        if (s.optString("totsVkAuthMode", "manual") != "autoApi") s.put("totsVkAuthMode", "manual")
        // WDTToR: воркеры кратны 9 (одна группа), обфускация audio/video,
        // режим хешей manual/autoApi.
        val wdttWorkers = s.optInt("wdttWorkers", 9).coerceIn(9, 108)
        s.put("wdttWorkers", (wdttWorkers / 9) * 9)
        if (s.optString("wdttObfs", "audio") !in setOf("audio", "video")) {
            s.put("wdttObfs", "audio")
        }
        if (s.optString("wdttVkAuthMode", "manual") != "autoApi") {
            s.put("wdttVkAuthMode", "manual")
        }
        s.put("wdttLocalPort", s.optInt("wdttLocalPort", 9000).coerceIn(1024, 65535))
        s.put("wdttDeviceId", s.optString("wdttDeviceId", "").trim())
        // MRTT: воркеры 1..162 (потолок ядра), перечисления — только известные
        // значения, device id и TURN-хосты без пробелов по краям.
        s.put("mrttWorkers", s.optInt("mrttWorkers", 9).coerceIn(1, 162))
        if (s.optString("mrttObfs", "audio") !in setOf("audio", "video")) {
            s.put("mrttObfs", "audio")
        }
        if (s.optString("mrttTurnTransport", "udp") !in setOf("udp", "tcp")) {
            s.put("mrttTurnTransport", "udp")
        }
        if (s.optString("mrttCaptchaMode", "auto") !in setOf("auto", "wv", "rjs")) {
            s.put("mrttCaptchaMode", "auto")
        }
        if (s.optString("mrttNativeSrtp", "auto") !in setOf("auto", "dtls", "wrap")) {
            s.put("mrttNativeSrtp", "auto")
        }
        val bindingProvider = s.optString("mrttBindingProvider", "").trim()
        s.put("mrttBindingProvider", if (bindingProvider in setOf("vk", "max")) bindingProvider else "")
        s.put("mrttDeviceId", s.optString("mrttDeviceId", "").trim())
        s.put("mrttTurnHosts", s.optString("mrttTurnHosts", "").trim())
        s.put("mrttGoDns", s.optString("mrttGoDns", "").trim().ifEmpty { "yandex" })
        s.put("mrttNotls", s.optBoolean("mrttNotls", false))
        s.put("mrttMaxEnabled", s.optBoolean("mrttMaxEnabled", false))
        val authMode = s.optString("authMode", "manual")
        if (authMode !in setOf("manual", "autoApi", "autoVk", "externalHashes")) {
            s.put("authMode", "manual")
        }
        s.put("externalHashesUrl", s.optString("externalHashesUrl", "").trim())
        s.put("deviceId", ensureDeviceId())
        val sleepKey = LaLuneVpnService.SETTING_AUTO_SLEEP
        s.put(sleepKey, s.optBoolean(sleepKey, true))
        try {
            settingsFile.writeText(s.toString())
            context.sendBroadcast(Intent(LaLuneVpnService.ACTION_SETTINGS_CHANGED).setPackage(context.packageName))
        } catch (_: Exception) {}
    }

    private fun supportsProfileDns(protocol: String): Boolean =
        dnsProtocols.any { it.equals(protocol, ignoreCase = true) }

    private val dnsProtocols = listOf(PROTO_CSQTT, PROTO_CSQTT_219, PROTO_CSQTT_251,
        CoreManager.PROTO_CSQTTR, CoreManager.PROTO_ROVS, PROTO_TOTS, PROTO_MRTT, CoreManager.PROTO_WDTT)

    private fun replaceSettings(body: String): Pair<Int, String> = try {
        val s = JSONObject(body)
        if (!s.has("dns_profiles")) loadSettings().optJSONObject("dns_profiles")?.let { s.put("dns_profiles", it) }
        saveSettings(s); 200 to jsonOk("ok" to true)
    } catch (e: Exception) { 400 to jsonErr(e.message ?: "bad json") }

    private fun patchSettings(body: String): Pair<Int, String> = try {
        val patch = JSONObject(body); val s = loadSettings()
        patch.keys().forEach { k -> s.put(k, patch.get(k)) }
        saveSettings(s); 200 to jsonOk("ok" to true)
    } catch (e: Exception) { 400 to jsonErr(e.message ?: "bad json") }

    private fun readVkToken(): String? = try {
        if (!tokenFile.exists()) null
        else {
            val j = JSONObject(tokenFile.readText())
            val t = j.optString("Token", j.optString("token", ""))
            if (t.isBlank()) null else t
        }
    } catch (_: Exception) { null }

    private fun saveVkToken(token: String) {
        val iso = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())
        tokenFile.writeText(JSONObject().apply {
            put("Token", token); put("SavedAt", iso)
        }.toString())
        addLog("[VK] token saved to ${tokenFile.absolutePath}")
    }

    private fun readVkState(): JSONObject {
        val has = readVkToken() != null
        return JSONObject().apply {
            put("hasToken", has)
            put("fetching", vkLoginInProgress)
            put("progress", if (has) 100 else if (vkLoginInProgress) 40 else 0)
            put("message", if (has) "VK token active"
                else if (vkLoginInProgress) vkLoginMessage else "")
        }
    }

    private fun loadConfigs(): JSONArray = try {
        if (configsJson.exists()) JSONArray(configsJson.readText()) else JSONArray()
    } catch (_: Exception) { JSONArray() }

    private fun saveConfigs(arr: JSONArray) {
        try { configsJson.writeText(arr.toString()) } catch (_: Exception) {}
    }

    private fun findConfig(id: Long): JSONObject? {
        val arr = loadConfigs()
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            if (o.optLong("id") == id) return o
        }
        return null
    }

    private fun createConfig(body: String): Pair<Int, String> {
        return try {
            val b = JSONObject(body)
            val link = b.optString("link", "")
            val protocol = b.optString("protocol", PROTO_CSQTT)
            Log.i(TAG, "[API] POST /configs link_len=${link.length} protocol=$protocol")
            val parsed = if (link.isNotEmpty()) parseLink(link, protocol) else JSONObject().apply {
                put("protocol", protocol)
                put("peer", b.optString("peer", ""))
                put("password", b.optString("password", ""))
                put("hashes", b.optString("hashes", ""))
                put("name", b.optString("name", ""))
                put("profileId", b.optString("profileId", ""))
                put("profileToken", b.optString("profileToken", ""))
                put("clientIp", b.optString("clientIp", ""))
                put("transport", b.optString("transport", ""))
                put("url", b.optString("url", ""))
                put("urls", b.optString("urls", ""))
                put("volgaUrl", b.optString("volgaUrl", ""))
                put("relayUrl", b.optString("relayUrl", ""))
                put("relayToken", b.optString("relayToken", ""))
                put("maxToken", b.optString("maxToken", ""))
                put("maxUid", b.optString("maxUid", ""))
                put("server", b.optString("server", ""))
            }

            if (link.isNotEmpty() && parsed.optString("peer").isBlank()) {
                400 to jsonErr("Ссылка не содержит рабочего адреса сервера")
            } else {
                val id = System.currentTimeMillis()
                parsed.put("id", id); parsed.put("rawLink", link)
                val arr = loadConfigs(); arr.put(parsed); saveConfigs(arr)
                Log.i(TAG, "[API] /configs INSERTED id=$id peer=${LogRedactor.safePeer(parsed.optString("peer"))}")
                200 to jsonOk("id" to id)
            }
        } catch (e: Exception) {
            // Do not log/echo e.message: org.json embeds the full request body.
            Log.e(TAG, "[API] /configs insert failed: ${e.javaClass.simpleName}")
            400 to jsonErr(if (e is org.json.JSONException) "bad json" else (e.message ?: "bad json"))
        }
    }

    private fun updateConfig(id: Long, body: String): Pair<Int, String> = try {
        val b = JSONObject(body); val arr = loadConfigs()
        var found = false
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            if (o.optLong("id") == id) {
                b.keys().forEach { k -> o.put(k, b.get(k)) }
                o.put("id", id); found = true; break
            }
        }
        if (!found) 404 to jsonErr("not found")
        else { saveConfigs(arr); 200 to jsonOk("ok" to true) }
    } catch (e: Exception) { 400 to jsonErr(e.message ?: "bad json") }

    private fun deleteConfig(id: Long): Pair<Int, String> {
        val arr = loadConfigs(); val out = JSONArray()
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            if (o.optLong("id") != id) out.put(o)
        }
        saveConfigs(out); return 200 to jsonOk("ok" to true)
    }

    private fun readSelectedConfig(): JSONObject? = try {
        if (selectedConfigFile.exists()) JSONObject(selectedConfigFile.readText()) else null
    } catch (_: Exception) { null }

    private fun rememberTileProfile(id: Long) {
        // Persist only the ID, not another copy of the link or credentials.
        if (id > 0 && tilePrefs.getLong(lastTileProfileKey, 0) != id) {
            if (!tilePrefs.edit().putLong(lastTileProfileKey, id).commit()) {
                Log.w(TAG, "Could not persist the last selected Quick Settings profile")
            }
        }
    }

    private fun writeSelectedConfig(c: JSONObject) {
        rememberTileProfile(c.optLong("id", 0))
        try { selectedConfigFile.writeText(c.toString()) } catch (_: Exception) {}
    }

    private fun clearSelectedConfig() {
        // Migrate a pre-update selection before deselecting it in the UI.
        if (!tilePrefs.contains(lastTileProfileKey)) {
            rememberTileProfile(readSelectedConfig()?.optLong("id", 0) ?: 0)
        }
        try { selectedConfigFile.delete() } catch (_: Exception) {}
    }

    // ============================================================
    //  parseLink — csqtt-link (ProcessBuilder) → Lua → нативный
    // ============================================================

    private fun normalizeConfigLink(rawLink: String, selectedProtocol: String): Pair<String, String> {
        val trimmed = rawLink.trim()
            .replaceFirst("tots\\://", "tots://", ignoreCase = true)
            .replaceFirst("mrtt\\://", "mrtt://", ignoreCase = true)
            .replaceFirst("mrttsub\\://", "mrttsub://", ignoreCase = true)
        val schemes = listOf("rovs://", "jorey://", "soar://", "csqtt://", "csqttr://", "tots://", "wdtt://", "mrtt://", "mrttsub://")
        val match = schemes.mapNotNull { scheme ->
            val index = trimmed.indexOf(scheme, ignoreCase = true)
            if (index >= 0) index to scheme else null
        }.minByOrNull { it.first } ?: return trimmed to selectedProtocol

        val (index, scheme) = match
        val label = trimmed.substring(0, index)
            .trim().trimEnd(':').trim().lowercase(Locale.ROOT).replace(Regex("\\s+"), " ")
        val explicitProtocol = when (label) {
            "csqtt 2.1.9" -> PROTO_CSQTT_219
            "csqtt 2.5.1" -> PROTO_CSQTT_251
            "rovs" -> CoreManager.PROTO_ROVS
            "csqttr" -> CoreManager.PROTO_CSQTTR
            "tots" -> PROTO_TOTS
            // Подпись «WDTToR (WDTT)» в нижнем регистре — «wdttor (wdtt)».
            "wdttor", "wdttor (wdtt)", "wdtt", "wdtto" -> CoreManager.PROTO_WDTT
            "mrtt", "mrttsub" -> PROTO_MRTT
            else -> null
        }

        val uri = trimmed.substring(index).trim().lineSequence().firstOrNull().orEmpty()
        val normalizedScheme = scheme.lowercase(Locale.ROOT)
        val isOpaqueCsqtt = normalizedScheme == "csqtt://" &&
            !uri.substringAfter("://").startsWith("connect?", ignoreCase = true)
        val effectiveProtocol = explicitProtocol ?: when {
            normalizedScheme == "jorey://" -> "Jorey"
            normalizedScheme == "soar://" -> PROTO_SOAR
            normalizedScheme == "rovs://" -> CoreManager.PROTO_ROVS
            normalizedScheme == "csqttr://" -> CoreManager.PROTO_CSQTTR
            normalizedScheme == "tots://" -> PROTO_TOTS
            normalizedScheme == "wdtt://" -> CoreManager.PROTO_WDTT
            normalizedScheme == "mrtt://" || normalizedScheme == "mrttsub://" -> PROTO_MRTT
            isOpaqueCsqtt && selectedProtocol.equals(PROTO_CSQTT_219, ignoreCase = true) -> PROTO_CSQTT_251
            else -> selectedProtocol
        }
        val canonicalUri = if (normalizedScheme == "csqttr://") {
            "csqtt://" + uri.substringAfter("://")
        } else {
            uri
        }
        return canonicalUri to effectiveProtocol
    }

    private fun parseLink(link: String, protocol: String = PROTO_CSQTT): JSONObject {
        val (normalizedLink, effectiveProtocol) = normalizeConfigLink(link, protocol)
        val lower = normalizedLink.trim().lowercase(Locale.ROOT)
        require(!retiredProtocol(effectiveProtocol) &&
            !lower.startsWith("wdtt://") && !lower.startsWith("mrtt://") &&
            !lower.startsWith("mrttsub://")) { "Этот протокол больше не поддерживается" }
        if (lower.startsWith("soar://")) {
            val encoded = normalizedLink.substringAfter("://")
            require(encoded.length in 1..16_384 && Regex("[A-Za-z0-9_-]+={0,2}").matches(encoded)) {
                "Invalid Soar profile link"
            }
            val config = JSONObject(String(Base64.decode(encoded, Base64.URL_SAFE), Charsets.UTF_8))
            val zone = config.getString("zone")
            val resolvers = config.getJSONArray("resolvers")
            require(zone.length in 1..253 && zone.matches(Regex("[A-Za-z0-9.-]+")) &&
                config.getString("pubkey").length in 43..44 && resolvers.length() in 1..16 &&
                (0 until resolvers.length()).all { resolvers.opt(it) is String }) { "Invalid Soar configuration" }
            return JSONObject().put("protocol", PROTO_SOAR).put("peer", zone)
                .put("name", zone).put("rawLink", normalizedLink).put("soarConfig", config)
        }
        if (lower.startsWith("jorey://")) {
            val encoded = normalizedLink.substringAfter("://")
            require(encoded.length in 1..32768) { "Invalid Jorey config size" }
            val config = JSONObject(String(Base64.decode(encoded, Base64.URL_SAFE), Charsets.UTF_8))
            val peer = config.getString("wss")
            require(config.getInt("version") == 1 && peer.isNotEmpty() &&
                listOf("https", "seed", "tlsName", "caPem").all { config.getString(it).isNotEmpty() } &&
                Regex("[a-fA-F0-9]{64}").matches(config.getString("psk"))) { "Invalid Jorey config" }
            return JSONObject().put("protocol", "Jorey").put("peer", peer)
                .put("name", peer).put("rawLink", normalizedLink)
        }
        if (lower.startsWith("tots://")) {
            return parseTots(normalizedLink)
        }
        return parseCsqtt(normalizedLink, effectiveProtocol).apply {
            when {
                effectiveProtocol.equals(PROTO_CSQTT_251, ignoreCase = true) ->
                    put("protocol", PROTO_CSQTT_251)
                effectiveProtocol.equals(CoreManager.PROTO_ROVS, ignoreCase = true) ->
                    put("protocol", CoreManager.PROTO_ROVS)
                effectiveProtocol.equals(CoreManager.PROTO_CSQTTR, ignoreCase = true) ->
                    put("protocol", CoreManager.PROTO_CSQTTR)
            }
        }
    }

    private fun parseTots(link: String): JSONObject {
        require(link.startsWith("tots://", ignoreCase = true)) { "invalid ToTS URI" }
        val encoded = link.substringAfter("://").trim()
        require(encoded.isNotEmpty()) { "empty ToTS payload" }
        val decoded = try {
            String(Base64.decode(encoded, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING), Charsets.UTF_8)
        } catch (e: Exception) {
            throw IllegalArgumentException("invalid ToTS base64")
        }
        val cfg = try { JSONObject(decoded) } catch (_: Exception) {
            throw IllegalArgumentException("invalid ToTS JSON")
        }
        val peer = cfg.optString("peer", "").trim()
        require(peer.isNotEmpty()) { "ToTS config has no peer" }
        val version = cfg.optInt("version", 0)
        require(version == 1) { "unsupported ToTS config version: $version" }
        return JSONObject().apply {
            put("protocol", PROTO_TOTS)
            put("peer", peer)
            put("password", cfg.optString("password", ""))
            put("name", "ToTS · $peer")
            put("rawLink", link)
            put("totsConfig", cfg)
        }
    }

    /**
     * Разбирает wdtt:// ссылку: host:dtls:wg:local:password:hashes.
     *
     * Пароль не содержит ':', поэтому split с ограничением 6 безопасен; хеши
     * разделены запятыми и уходят в поле hashes как есть.
     */
    private fun parseWdtt(link: String): JSONObject {
        require(link.startsWith("wdtt://", ignoreCase = true)) { "invalid WDTToR URI" }
        val body = link.substringAfter("://").trim()
        require(body.isNotEmpty()) { "empty WDTToR payload" }

        val parts = body.split(":", limit = 6)
        require(parts.size >= 5) {
            "WDTToR link needs host:dtls:wg:local:password:hashes"
        }
        val host = parts[0].trim()
        require(host.isNotEmpty()) { "WDTToR link has no server address" }
        val dtlsPort = parts[1].trim()
        val password = parts[4].trim()
        require(password.isNotEmpty()) { "WDTToR link has no connection password" }
        val hashes = if (parts.size >= 6) parts[5].trim() else ""

        val peer = if (dtlsPort.isEmpty()) host else "$host:$dtlsPort"
        return JSONObject().apply {
            put("protocol", CoreManager.PROTO_WDTT)
            put("peer", peer)
            put("password", password)
            put("hashes", hashes)
            put("name", "WDTToR · $host")
            // Ядро умеет разбирать ссылку само, поэтому сохраняем её целиком.
            put("rawLink", link)
        }
    }

    // ============================================================
    //  MRTT — mrtt:// и mrttsub:// (AES-256-GCM, как в клиенте MRTT)
    // ============================================================

    /**
     * Разбирает `mrtt://<base64url>` (и `mrttsub://` — берётся первая ссылка).
     *
     * Формат: 12-байтный nonce || AES-256-GCM ciphertext, ключ — SHA-256 от
     * ASCII-строки "mrtt-chiper-key". Внутри — query-строка (возможно с
     * префиксом `connect?`), поля разделены `&` или `;` и URL-декодированы:
     * `v` (2 или 3), `name`, `host`, `peer` (порт), `password`, `client`,
     * `workers`, `dk`, `sa`, `binding` (только v3 — JSON привязки TURN).
     *
     * Правила совпадают с LegacyMrttLink.kt из клиента MRTT. Пароль и grant
     * не логируются; в конфиге остаётся исходная ссылка и JSON привязки.
     */
    private fun parseMrtt(link: String): JSONObject {
        val text = link.trim()
        if (text.length > MRTT_MAX_LINK_LEN) {
            throw IllegalArgumentException("Ссылка MRTT слишком длинная")
        }
        if (text.lowercase(Locale.ROOT).startsWith("mrttsub://")) {
            return parseMrttSubscription(text)
        }
        if (!text.startsWith("mrtt://", ignoreCase = true)) {
            throw IllegalArgumentException("Это не ссылка mrtt://")
        }
        val payload = text.substring("mrtt://".length)
        require(payload.isNotEmpty()) { "Пустая ссылка MRTT" }
        val plain = mrttDecrypt(payload)
        val query = plain.removePrefix("connect?").replace("&amp;", "&")

        val fields = LinkedHashMap<String, String>()
        for (field in query.split('&', ';')) {
            if (field.isEmpty()) continue
            val separator = field.indexOf('=')
            require(separator > 0) { "Некорректное поле в ссылке MRTT" }
            val key = mrttUrlDecode(field.substring(0, separator))
            val value = mrttUrlDecode(field.substring(separator + 1))
            require(fields.put(key, value) == null) { "Поле $key повторяется в ссылке MRTT" }
        }

        val version = fields["v"]
        require(version == "2" || version == "3") { "Неподдерживаемая версия ссылки MRTT" }

        val rawHost = fields["host"]?.removeSurrounding("[", "]")
            ?: throw IllegalArgumentException("В ссылке MRTT нет адреса сервера")
        require(rawHost.isNotEmpty()) { "В ссылке MRTT нет адреса сервера" }
        val port = fields["peer"]?.toIntOrNull()
            ?: throw IllegalArgumentException("Некорректный порт сервера MRTT")
        require(port in 1..65535) { "Некорректный порт сервера MRTT" }

        // IPv6-хост приходит без скобок: в peer он обязан быть в них.
        val displayHost = if (':' in rawHost) "[$rawHost]" else rawHost
        val peer = "$displayHost:$port"
        val address = try {
            java.net.URI("udp://$peer")
        } catch (_: Exception) {
            throw IllegalArgumentException("Некорректный адрес сервера MRTT")
        }
        require(
            address.host != null && address.port in 1..65535 && address.rawUserInfo == null &&
                address.rawPath.isNullOrEmpty() && address.rawQuery == null && address.rawFragment == null
        ) { "Некорректный адрес сервера MRTT" }

        val password = fields["password"].orEmpty()
        require(password.length <= 256 && password.none { it.isISOControl() || it == '|' }) {
            "Некорректный пароль в ссылке MRTT"
        }

        var binding = ""
        if (version == "3") {
            require(password.isNotBlank()) { "Ссылка MRTT с привязкой должна содержать пароль" }
            // Пустое поле — привязки нет (личный MAX или VK-хеши).
            val rawBinding = fields["binding"].orEmpty().trim()
            if (rawBinding.isNotEmpty()) {
                require(rawBinding.length <= 8192) { "Привязка TURN в ссылке MRTT слишком длинная" }
                validateMrttBindings(rawBinding, peer)
                binding = rawBinding
            }
        }

        val name = fields["name"]?.takeIf { it.isNotBlank() }?.take(100) ?: "MRTT $rawHost"

        return JSONObject().apply {
            put("protocol", PROTO_MRTT)
            put("peer", peer)
            put("password", password)
            put("name", name)
            put("rawLink", text)
            // JSON привязки нужен пути запуска: из него собираются
            // MRTT_BINDING_* в окружении ядра.
            if (binding.isNotEmpty()) put("binding", binding)
        }
    }

    /**
     * Подписка `mrttsub://`: зашифрованный JSON `{v:1, name, links:[{name, link}]}`.
     * Бэкенд хранит один конфиг, поэтому берётся первая ссылка подписки —
     * как в десктопном бэкенде.
     */
    private fun parseMrttSubscription(link: String): JSONObject {
        if (link.length > MRTT_MAX_SUBSCRIPTION_LEN) {
            throw IllegalArgumentException("Подписка MRTT слишком длинная")
        }
        val payload = link.substringAfter("://").trim()
        require(payload.isNotEmpty()) { "Пустая подписка MRTT" }
        val plain = mrttDecrypt(payload)
        val document = try {
            JSONObject(plain)
        } catch (_: Exception) {
            throw IllegalArgumentException("Некорректная подписка MRTT")
        }
        require(document.optInt("v", 0) == 1) { "Неподдерживаемая версия подписки MRTT" }
        val entries = document.optJSONArray("links")
            ?: throw IllegalArgumentException("В подписке MRTT нет ссылок")
        require(entries.length() in 1..1000) { "Некорректное число ссылок в подписке MRTT" }
        val first = entries.optJSONObject(0)
            ?: throw IllegalArgumentException("Некорректная ссылка в подписке MRTT")
        val firstLink = first.optString("link", "").trim()
        require(firstLink.isNotEmpty()) { "Некорректная ссылка в подписке MRTT" }
        val config = parseMrtt(firstLink)
        val label = first.optString("name", "").trim().take(100)
        if (label.isNotEmpty()) config.put("name", label)
        return config
    }

    /** AES-256-GCM: 12-байтный nonce || ciphertext, base64url без паддинга. */
    private fun mrttDecrypt(payload: String): String {
        val envelope = try {
            Base64.decode(payload, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        } catch (_: Exception) {
            try {
                Base64.decode(payload, Base64.DEFAULT)
            } catch (_: Exception) {
                throw IllegalArgumentException("Ссылка MRTT повреждена")
            }
        }
        require(envelope.size >= 28) { "Ссылка MRTT повреждена" }
        val key = javax.crypto.spec.SecretKeySpec(
            MessageDigest.getInstance("SHA-256").digest(MRTT_FORMAT_KEY.toByteArray(Charsets.UTF_8)),
            "AES",
        )
        return try {
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                javax.crypto.Cipher.DECRYPT_MODE,
                key,
                javax.crypto.spec.GCMParameterSpec(128, envelope, 0, 12),
            )
            String(cipher.doFinal(envelope, 12, envelope.size - 12), Charsets.UTF_8)
        } catch (e: Exception) {
            throw IllegalArgumentException("Ссылка MRTT повреждена")
        }
    }

    private fun mrttUrlDecode(value: String): String = try {
        URLDecoder.decode(value, "UTF-8")
    } catch (_: Exception) {
        throw IllegalArgumentException("Некорректное поле в ссылке MRTT")
    }

    /**
     * Привязка TURN из v3-ссылки: один объект или массив `bindings`
     * (1..2 аккаунта), выбранный провайдер и совпадение адреса с конфигом.
     */
    private fun validateMrttBindings(raw: String, peer: String) {
        val root = try {
            JSONObject(raw)
        } catch (_: Exception) {
            throw IllegalArgumentException("Некорректная привязка TURN в ссылке MRTT")
        }
        val rawEntries = root.opt("bindings")
        val entries: List<JSONObject> = when (rawEntries) {
            null -> listOf(root)
            is JSONArray -> (0 until rawEntries.length()).map { index ->
                rawEntries.optJSONObject(index)
                    ?: throw IllegalArgumentException("Некорректный список привязок TURN")
            }
            is JSONObject -> listOf(rawEntries)
            else -> throw IllegalArgumentException("Некорректный список привязок TURN")
        }
        require(entries.size in 1..2) { "Привязка MRTT должна содержать один или два аккаунта" }
        entries.forEach { entry -> validateMrttBindingEntry(entry, peer) }

        val providers = entries.map { it.optString("provider", "").trim() }
        require(providers.distinct().size == providers.size) { "В привязке MRTT повторяются провайдеры" }
        val selected = root.optString("selected", "").trim().ifEmpty { providers.first() }
        require(selected == "vk" || selected == "max") { "В привязке MRTT неверно выбран провайдер" }
        require(selected in providers) { "В привязке MRTT нет выбранного провайдера" }
        val active = entries.first { it.optString("provider", "").trim() == selected }
        require(active.optString("peer", "").trim() == peer) { "У привязки MRTT другой адрес подключения" }
    }

    private fun validateMrttBindingEntry(entry: JSONObject, peer: String) {
        val provider = entry.optString("provider", "").trim()
        require(provider == "vk" || provider == "max") { "Привязка MRTT с неизвестным провайдером" }
        require(entry.optString("peer", "").trim() == peer) { "У привязки MRTT другой адрес подключения" }

        val endpoint = entry.optString("url", "").trim()
        val url = try {
            java.net.URI(endpoint)
        } catch (_: Exception) {
            throw IllegalArgumentException("Некорректный адрес API привязки MRTT")
        }
        require(
            url.scheme == "https" && url.host != null && url.rawUserInfo == null &&
                url.rawPath == "/api/turn-binding" && url.rawQuery == null && url.rawFragment == null
        ) { "Некорректный адрес API привязки MRTT" }

        require(MRTT_GRANT_RE.matches(entry.optString("grant", "").trim())) {
            "Некорректный ключ привязки MRTT"
        }
        val workers = if (entry.has("workers")) entry.optInt("workers", 20) else 20
        require(workers in 1..100) { "Некорректное число потоков в привязке MRTT" }

        val pin = entry.optString("pin", "").trim()
        if (pin.isNotEmpty()) {
            require(pin.startsWith("sha256/")) { "Некорректный отпечаток сертификата в привязке MRTT" }
            val digest = pin.removePrefix("sha256/")
            val decoded = try {
                Base64.decode(digest, Base64.DEFAULT)
            } catch (_: Exception) {
                try {
                    Base64.decode(digest, Base64.URL_SAFE or Base64.NO_WRAP)
                } catch (_: Exception) {
                    ByteArray(0)
                }
            }
            require(decoded.size == 32) { "Некорректный отпечаток сертификата в привязке MRTT" }
        }

        val dnsDomain = entry.optString("dns", "").trim()
        if (dnsDomain.isNotEmpty()) {
            require(dnsDomain.length <= 120 && MRTT_DNS_DOMAIN_RE.matches(dnsDomain)) {
                "Некорректный домен MDTT в привязке MRTT"
            }
            require(MRTT_DNS_KEY_RE.matches(entry.optString("dk", "").trim())) {
                "Некорректный ключ MDTT в привязке MRTT"
            }
        }
    }

    private fun parseCsqtt(link: String, protocol: String = PROTO_CSQTT): JSONObject {
        if (protocol.equals("CSQTT 2.1.9", ignoreCase = true)) {
            Log.i(TAG, "[PARSE][CSQTT 2.1.9] parsing plain link; csqtt-link decryption skipped")
            return parseCsqttNative(link).apply {
                put("protocol", "CSQTT 2.1.9")
                put("rawLink", link)
            }
        }
        Log.i(TAG, "[PARSE][CSQTT] start, link_len=${link.length}")

        // ---- 1. csqtt-link (libcsqtt-link.so через ProcessBuilder) ----
        val isRovsLink = link.startsWith("rovs://", ignoreCase = true)
        val json = if (isRovsLink) CsqttLink.parseRovs(link) else CsqttLink.parse(context, link)
        if (json != null) {
            try {
                val host = json.optString("host", "")
                val port = json.optInt("port", 0)
                if (host.isNotEmpty() && port > 0) {
                    val peer = if (':' in host) "[$host]:$port" else "$host:$port"
                    val hashesArr = json.optJSONArray("hashes")
                    val hashesStr = StringBuilder()
                    if (hashesArr != null) {
                        for (i in 0 until hashesArr.length()) {
                            if (i > 0) hashesStr.append(',')
                            hashesStr.append(hashesArr.getString(i))
                        }
                    }
                    Log.i(TAG, "[PARSE][CSQTT] csqtt-link OK")
                    return JSONObject().apply {
                        put("protocol", "CSQTT")
                        put("peer", peer)
                        put("password", json.optString("password", ""))
                        put("hashes", hashesStr.toString())
                        put("name", peer)
                        put("rawLink", link)
                    }
                } else {
                    Log.w(TAG, "[PARSE][CSQTT] csqtt-link returned empty host/port")
                }
            } catch (e: Exception) {
                Log.w(TAG, "[PARSE][CSQTT] csqtt-link json parse failed: ${e.message}")
            }
        } else {
            Log.w(TAG, "[PARSE][CSQTT] csqtt-link returned null (not available or failed)")
        }

        if (isRovsLink) throw IllegalArgumentException("Некорректная ссылка RoVS")

        // ---- 2. Lua ----
        val lua = luaRuntime
        if (lua != null) {
            Log.i(TAG, "[PARSE][CSQTT] trying Lua (csqtt_decode.lua)...")
            val decoded = lua.decodeCsqttLink(link)
            if (decoded != null) {
                Log.i(TAG, "[PARSE][CSQTT] Lua OK: peer=${LogRedactor.safePeer(decoded.peer)}")
                return JSONObject().apply {
                    put("protocol", "CSQTT")
                    put("peer", decoded.peer)
                    put("password", decoded.password)
                    put("hashes", decoded.hashes)
                    put("name", if (decoded.name.isEmpty()) decoded.peer else decoded.name)
                    put("rawLink", link)
                }
            } else {
                Log.w(TAG, "[PARSE][CSQTT] Lua returned null")
            }
        } else {
            Log.w(TAG, "[PARSE][CSQTT] luaRuntime not initialized, skip")
        }

        // ---- 3. Нативный fallback ----
        Log.i(TAG, "[PARSE][CSQTT] trying native fallback...")
        return parseCsqttNative(link)
    }

    private fun parseCsqttNative(link: String): JSONObject {
        val out = JSONObject().apply {
            put("protocol", PROTO_CSQTT); put("peer", ""); put("password", "")
            put("hashes", ""); put("name", "")
        }
        if (!link.startsWith("csqtt://", ignoreCase = true)) {
            out.put("peer", link); return out
        }
        val rest = link.removePrefix("csqtt://")
        if (rest.startsWith("connect?")) {
            val query = rest.removePrefix("connect?")
            var host = ""; var port = ""; var password = ""; var hashes = ""
            query.split("&").forEach { kv ->
                val idx = kv.indexOf('=')
                if (idx > 0) {
                    val k = kv.substring(0, idx); val v = kv.substring(idx + 1)
                    when (k) {
                        "host" -> host = v
                        "peer" -> port = v
                        "password" -> password = v
                        "hashes" -> hashes = v.replace('+', ',')
                    }
                }
            }
            val peer = "$host:$port"
            out.put("peer", peer); out.put("password", password)
            out.put("hashes", hashes); out.put("name", peer)
        }
        return out
    }

    private inline fun withVpnLifecycle(
        allowCleanup: Boolean = false,
        run: () -> Pair<Int, String>,
    ): Pair<Int, String> {
        if (!vpnLifecycle.tryLock()) return 409 to jsonErr("VPN operation in progress")
        try {
            if (temporaryCleanupPending) {
                if (LaLuneVpnService.snapshotConfigId == 0L) {
                    temporaryCleanupPending = false
                    temporaryMeasurement = false
                } else if (!allowCleanup) return 409 to jsonErr("temporary VPN has not disconnected")
            }
            return run()
        } finally {
            vpnLifecycle.unlock()
        }
    }

    private fun vpnMeasure(body: String): Pair<Int, String> {
        val request = try { JSONObject(body) } catch (_: Exception) {
            return 400 to jsonErr("invalid measurement request")
        }
        val temporary = request.opt("temporary") as? Boolean
            ?: return 400 to jsonErr("missing temporary flag")
        val id = request.optLong("configId", 0)
        if (!temporary) {
            if (id <= 0 || !LaLuneVpnService.snapshotConnected || LaLuneVpnService.snapshotConfigId != id) {
                return 409 to jsonErr("requested VPN profile is not connected")
            }
            return probeVpnLatency(id)
        }
        if (vpnState !in listOf("disconnected", "error") || LaLuneVpnService.snapshotConnected ||
            LaLuneVpnService.snapshotConfigId != 0L) return 409 to jsonErr("VPN is not disconnected")
        // Do not start a permission Activity from a time-limited measurement;
        // a late result could start a VPN after the temporary session ends.
        if (VpnService.prepare(context) != null) {
            return 403 to jsonErr("Сначала разрешите VPN обычным подключением")
        }
        val link = request.optString("link", "")
        val profile = when {
            id > 0 && link.isEmpty() -> findConfig(id) ?: return 404 to jsonErr("profile not found")
            id == 0L && link.isNotEmpty() -> try {
                parseLink(link, request.optString("protocol", PROTO_CSQTT)).put("id", -1)
            } catch (_: Exception) { return 400 to jsonErr("invalid profile link") }
            else -> return 400 to jsonErr("provide a profile id or link")
        }
        val profileId = profile.getLong("id")
        temporaryMeasurement = true
        val outcome = try {
            val start = vpnConnect("{}", profile)
            if (start.first != 200) start else {
                val deadline = android.os.SystemClock.elapsedRealtime() + 95_000
                while (android.os.SystemClock.elapsedRealtime() < deadline && vpnState != "error" &&
                    LaLuneVpnService.snapshotConfigId == profileId && !LaLuneVpnService.snapshotConnected) {
                    Thread.sleep(150)
                }
                if (LaLuneVpnService.snapshotConnected && LaLuneVpnService.snapshotConfigId == profileId) {
                    probeVpnLatency(profileId)
                } else 504 to jsonErr("temporary VPN did not become ready")
            }
        } finally {
            // The temporary START has already been submitted; never release the
            // lifecycle guard while the service is still using this profile.
            temporaryCleanupPending = LaLuneVpnService.snapshotConfigId != 0L
            vpnDisconnect(sendStop = temporaryCleanupPending, temporary = true)
            val deadline = android.os.SystemClock.elapsedRealtime() + 5_000
            while (LaLuneVpnService.snapshotConfigId != 0L && android.os.SystemClock.elapsedRealtime() < deadline) {
                Thread.sleep(50)
            }
            temporaryCleanupPending = LaLuneVpnService.snapshotConfigId != 0L
            temporaryMeasurement = temporaryCleanupPending
        }
        return if (!temporaryCleanupPending) outcome
        else 409 to jsonErr("temporary VPN has not disconnected")
    }

    private fun probeVpnLatency(id: Long): Pair<Int, String> {
        val latency = LaLuneVpnService.probeTunnelLatency(id)
            ?: return 504 to jsonErr("tunnel latency probe did not respond")
        return 200 to jsonOk("latencyMs" to latency)
    }

    // Called only by the system-bound tile in this process, not by a new HTTP
    // route. Resolve the ID against current configs, never the old snapshot:
    // edited configurations stay current and deleted ones cannot reconnect.
    internal fun toggleFromQuickSettings(disconnect: Boolean): Int =
        withVpnLifecycle(allowCleanup = disconnect) {
            if (disconnect) {
                if (LaLuneVpnService.snapshotConnected) vpnDisconnect() else 200 to "{}"
            } else if (LaLuneVpnService.snapshotConfigId != 0L ||
                vpnState in listOf("connecting", "checking") ||
                LaLuneVpnService.snapshotConnected
            ) {
                409 to jsonErr("VPN operation in progress")
            } else if (VpnService.prepare(context) != null) {
                403 to jsonErr("VPN consent required")
            } else {
                val lastId = tilePrefs.getLong(lastTileProfileKey, 0).takeIf { it > 0 }
                    ?: readSelectedConfig()?.optLong("id", 0)
                    ?: 0
                val profile = if (lastId > 0) findConfig(lastId) else null
                if (profile == null) 404 to jsonErr("no saved config selected")
                else vpnConnect("{}", tileProfile = profile)
            }
        }.first

    private fun vpnConnect(
        body: String,
        temporaryProfile: JSONObject? = null,
        tileProfile: JSONObject? = null,
    ): Pair<Int, String> {
        // A new connection attempt starts with an empty log (the file itself is
        // truncated when the core starts).
        logs.clear()
        val persistedSettings = loadSettings()
        val requestedId = try { JSONObject(body).optLong("configId", 0) } catch (_: Exception) { 0 }
        val sel = temporaryProfile ?: tileProfile ?: (if (requestedId != 0L) {
            findConfig(requestedId)?.also { writeSelectedConfig(it) }
                ?: return 404 to jsonErr("config not found")
        } else {
            readSelectedConfig()
        }) ?: return 400 to jsonErr("no config selected")
        val selectedId = sel.optLong("id", 0)
        if (selectedId == 0L) return 400 to jsonErr("no config selected")
        val protocol = sel.optString("protocol", PROTO_CSQTT)
        if (retiredProtocol(protocol)) {
            return 400 to jsonErr("Этот протокол больше не поддерживается")
        }
        val settings = CoreManager.effectiveSettings(persistedSettings, protocol)
        val profileDns = persistedSettings.optJSONObject("dns_profiles")?.optJSONObject(selectedId.toString())
        if (profileDns != null) {
            val encrypted = profileDns.optString("dns_type") != "dns"
            if ((encrypted && !LaluneDns.available) || runCatching { DnsProfile.validate(profileDns) }.isFailure) {
                return 400 to jsonErr("Некорректный или недоступный профиль DNS")
            }
            if (!supportsProfileDns(protocol)) {
                return 400 to jsonErr("Этот протокол использует собственный DNS")
            }
            if (settings.optString("ipRoutingMode") == "whitelist" || settings.optString("ipRoutingIps").isNotBlank()) {
                return 400 to jsonErr("Пользовательский DNS пока несовместим с правилами IP на Android")
            }
        }
        addLog("[VPN] connect requested: configId=$selectedId protocol=$protocol")
        if (protocol.equals(PROTO_SOAR, ignoreCase = true)) {
            if (settings.optString("ipRoutingMode") == "whitelist") {
                return 400 to jsonErr("Soar не поддерживает белый список IP: DNS работает через виртуальные адреса")
            }
            val config = runCatching { parseLink(sel.optString("rawLink"), PROTO_SOAR).optJSONObject("soarConfig") }
                .getOrNull() ?: return 400 to jsonErr("Invalid Soar configuration")
            val runtime = JSONObject().put("soarConfig", config).put("mtu", 1300)
            try { totsRuntimeFile.writeText(runtime.toString()) }
            catch (_: Exception) { return 500 to jsonErr("Cannot prepare Soar runtime") }
            return beginVpnService(
                selectedId, temporary = temporaryProfile != null,
                fromTile = tileProfile != null, protocolOverride = PROTO_SOAR,
            )
        }
        val cm = coreManager ?: return 500 to jsonErr("coreManager not ready")

        if (cm.getCorePath(protocol) == null) {
            if (protocol.equals(CoreManager.PROTO_JOREY, ignoreCase = true)) {
                return 500 to jsonErr("Ядро Jorey входит в APK LaLune. Установите сборку с поддержкой Jorey.")
            }
            addLog("[VPN] $protocol core not installed, downloading...")
            if (!cm.downloadCore(protocol)) return 500 to jsonErr("core download failed")
        }

        if (protocol.equals(CoreManager.PROTO_JOREY, ignoreCase = true)) {
            val raw = sel.optString("rawLink").trim()
            if (raw.isEmpty()) return 400 to jsonErr("no Jorey profile link")
            val runtime = JSONObject()
                .put("joreyLink", raw)
                .put("virtualIp", "10.0.0.33")
                .put("mtu", 1400)
            try { totsRuntimeFile.writeText(runtime.toString()) }
            catch (_: Exception) { return 500 to jsonErr("cannot prepare Jorey runtime") }
            return beginVpnService(
                selectedId, temporary = temporaryProfile != null, fromTile = tileProfile != null,
                protocolOverride = CoreManager.PROTO_JOREY,
            )
        }

        if (protocol.equals(PROTO_TOTS, ignoreCase = true)) {
            val raw = sel.optString("rawLink", "")
            if (raw.isBlank()) return 400 to jsonErr("no ToTS config link")
            val runtime = try { buildTotsRuntime(raw, settings) }
            catch (e: Exception) { return 400 to jsonErr(e.message ?: "invalid ToTS config") }
            try { totsRuntimeFile.writeText(runtime.toString()) }
            catch (_: Exception) { return 500 to jsonErr("cannot prepare ToTS runtime") }
            addLog("[VPN] ToTS runtime prepared; requesting Android VPN service")

            return beginVpnService(
                selectedId, temporary = temporaryProfile != null, fromTile = tileProfile != null,
                protocolOverride = PROTO_TOTS, profileDns = profileDns,
            )
        } else {
            try { totsRuntimeFile.delete() } catch (_: Exception) {}
        }

        // MRTT: серверная привязка TURN из v3-ссылки уходит в окружение ядра
        // (MRTT_BINDING_*), личный MAX — в max-turn.json, который пишет
        // MaxTurnBridge. Ядро стартует в packet-режиме на 127.0.0.1:52230,
        // поэтому дальше работает обычный путь CSQTT: VpnService мостит TUN↔UDP.
        var mrttBinding = ""
        if (protocol.equals(PROTO_MRTT, ignoreCase = true)) {
            // Ссылка хранится целиком, поэтому привязку пересобираем из неё при
            // каждом запуске: перепривязка аккаунта на VPS не требует правки
            // конфига. Сохранённое поле — запасной вариант.
            val rawLink = sel.optString("rawLink", "").trim()
            mrttBinding = if (rawLink.startsWith("mrtt://", ignoreCase = true) ||
                rawLink.startsWith("mrttsub://", ignoreCase = true)
            ) {
                try {
                    parseMrtt(rawLink).optString("binding", "").trim()
                } catch (_: Exception) {
                    sel.optString("binding", "").trim()
                }
            } else {
                sel.optString("binding", "").trim()
            }
            if (mrttBinding.isNotEmpty()) {
                val bindingError = cm.mrttBindingError(
                    mrttBinding,
                    settings.optString("mrttBindingProvider", ""),
                )
                if (bindingError != null) return 400 to jsonErr(bindingError)
                addLog("[VPN] MRTT: серверная привязка TURN подготовлена")
            } else if (settings.optBoolean("mrttMaxEnabled", false)) {
                // TURN для личного MAX пишет скрытый WebView (startMaxTurn из
                // Dart). Файла на старте обычно ещё нет: скрытый WebView только
                // открывает страницу MAX, и ядро ждёт его до 90 секунд
                // (awaitInjectedCreds в клиенте), а не падает сразу.
                val maxTurn = File(appDir, "max-turn.json")
                addLog(
                    if (maxTurn.isFile) "[VPN] MRTT: личный MAX, max-turn.json на месте"
                    else "[VPN] MRTT: личный MAX, ждём max-turn.json от WebView (до 90 с)"
                )
            }
        }

        val peer = sel.optString("peer", settings.optString("peer", ""))
        if (peer.isNullOrEmpty()) return 400 to jsonErr("no config selected")

        val password = sel.optString("password", settings.optString("password", ""))

        // Fallback: если в конфиге хешей нет — берём из settings.vkHashes.
        // В режиме externalHashes хеши всегда скачиваются заново прямо перед
        // запуском ядра и не сохраняются на диск как постоянное значение.
        val cfgHashes = sel.optString("hashes", "")
        val authMode = settings.optString("authMode", "manual")
        val hashes = if (authMode.equals("externalHashes", ignoreCase = true)) {
            val publicUrl = settings.optString("externalHashesUrl", "").trim()
            if (publicUrl.isEmpty()) return 400 to jsonErr("external hashes URL is empty")
            try {
                addLog("[VPN] downloading external hashes from Yandex Disk")
                downloadExternalHashes(publicUrl).also {
                    addLog("[VPN] external hashes loaded (${it.split(',').size})")
                }
            } catch (e: Exception) {
                addLog("[VPN] external hashes failed: ${e.message.orEmpty()}")
                return 502 to jsonErr(e.message ?: "cannot download external hashes")
            }
        } else if (cfgHashes.isNotEmpty()) cfgHashes
        else settings.optString("vkHashes", "")

        // WDTToR «АвтоAPI»: создаём звонки прямо перед запуском ядра и
        // передаём их хеши. Ручной режим берёт хеши из конфига.
        val isWdtt = protocol.equals(CoreManager.PROTO_WDTT, ignoreCase = true)
        val wdttAutoApi = isWdtt &&
            settings.optString("wdttVkAuthMode", "manual").equals("autoApi", ignoreCase = true)
        val rovsAutoApi = protocol.equals(CoreManager.PROTO_ROVS, ignoreCase = true) && authMode == "autoApi"
        val finalHashes = if (wdttAutoApi || rovsAutoApi) {
            val token = readVkToken()
            if (token.isNullOrEmpty()) return 400 to jsonErr("Для АвтоAPI требуется авторизация ВК")
            val workers = settings.optInt(if (rovsAutoApi) "workers" else "wdttWorkers", DEFAULT_WORKERS)
            val aw = settings.optInt("autoApiWorkers", DEFAULT_AUTO_API_WORKERS)
            val count = callCountForWorkers(workers, aw)
            val created = mutableListOf<String>()
            addLog("[VK] $protocol АвтоAPI: запрашиваю $count звонк(ов)")
            for (slot in 0 until count) {
                if (slot > 0) Thread.sleep(if (count <= 4) 80L else 202L)
                val (callId, hash, errCode) = startVkCall(token)
                if (hash.isNotEmpty()) {
                    created.add(hash)
                    activeCallIds.add(callId)
                } else if (errCode in listOf(4, 5, 27, 28)) {
                    return 401 to jsonErr("VK token invalid")
                }
            }
            if (created.isEmpty()) return 500 to jsonErr("АвтоAPI не смог создать ни одного звонка")
            addLog("[VK] $protocol АвтоAPI: получено ${created.size} хеш(ей)")
            created.joinToString(",")
        } else {
            hashes
        }

        // MRTT без привязки и без личного MAX требует VK-хеши: ядро работает
        // с `-vk-auth account`, и без -vk соединение не поднимется.
        if (protocol.equals(PROTO_MRTT, ignoreCase = true) && mrttBinding.isEmpty() &&
            !settings.optBoolean("mrttMaxEnabled", false) && finalHashes.isBlank()
        ) {
            return 400 to jsonErr(
                "MRTT: нет VK-хешей — включите личный MAX, используйте серверную привязку или укажите хеши"
            )
        }

        // «Авто ВК»: токен уходит ядру по stdin, а не аргументом — аргументы
        // процесса видны в /proc любому, stdin принадлежит только ядру.
        // Действует на все CSQTT-ядра: раньше авто-режим жил лишь внутри
        // ветки CSQTTR, и на CSQTT/2.1.9/2.5.1 кнопка «Авто ВК» не работала.
        val autoVkToken = if (
            listOf(PROTO_CSQTT, PROTO_CSQTT_219, PROTO_CSQTT_251, CoreManager.PROTO_CSQTTR, CoreManager.PROTO_ROVS)
                .any { protocol.equals(it, ignoreCase = true) } &&
            settings.optString("authMode", "manual").equals("autoVk", ignoreCase = true)
        ) {
            readVkToken()?.trim()?.takeIf { it.isNotEmpty() }
                ?: return 400 to jsonErr("Авторизуйтесь в ВК перед подключением")
        } else {
            null
        }

        val started = cm.startCore(
            protocol = protocol,
            peer = peer,
            password = password,
            hashes = finalHashes,
            mrttBinding = mrttBinding,
            vkBootstrapToken = autoVkToken,
            onLog = { line -> addCoreLog(line) }
        )
        if (!started) return 500 to jsonErr("$protocol core start failed")

        if (temporaryProfile == null && settings.optBoolean("shareVpn", false)) startSocks5()

        return beginVpnService(
            selectedId, temporary = temporaryProfile != null, fromTile = tileProfile != null, protocolOverride = protocol,
            profileDns = profileDns,
        )
    }

    private fun beginVpnService(
        selectedId: Long,
        temporary: Boolean,
        fromTile: Boolean = false,
        protocolOverride: String? = null,
        profileDns: JSONObject? = null,
    ): Pair<Int, String> {
        pendingVpnDns = profileDns?.toString()
        LaLuneVpnService.snapshotConfigId = selectedId
        LaLuneVpnService.snapshotProtocol = protocolOverride ?: runCatching {
            findConfig(selectedId)?.optString("protocol").orEmpty()
        }.getOrDefault("")
        markVpnConnecting()
        // The temporary path does not need an Activity. Submit START before
        // returning to the caller so cleanup cannot overtake a posted START.
        if (temporary || fromTile) {
            // QS also reports the real framework result rather than posting a
            // background start that might fail after an "accepted" response.
            if (startVpnService()) {
                if (fromTile) luaRuntime?.onConnect()
                return 200 to jsonOk("ok" to true, "status" to "connecting")
            }
            pendingVpnDns = null
            LaLuneVpnService.snapshotConfigId = 0
            if (fromTile) {
                LaLuneVpnService.snapshotProtocol = ""
                coreManager?.stopCore()
                runCatching { totsRuntimeFile.delete() }
                stopSocks5()
            }
            return 500 to jsonErr("Не удалось запустить VPN-сервис")
        }
        mainHandler.post {
            val act = activity
            if (act == null) { startVpnService(); return@post }
            val intent = VpnService.prepare(act)
            if (intent != null) act.startActivityForResult(intent, REQ_VPN)
            else startVpnService()
        }
        luaRuntime?.onConnect()
        return 200 to jsonOk("ok" to true, "status" to "connecting")
    }

    private fun validateJazzWorkerCapacity(jazz: JSONObject, requestedWorkers: Int) {
        val roomCount = if (jazz.has("worker_rooms")) {
            val rooms = jazz.optJSONArray("worker_rooms")
                ?: throw IllegalArgumentException("Jazz worker_rooms must be an array")
            if (rooms.length() !in 1..50) {
                throw IllegalArgumentException("Jazz worker_rooms must contain 1..50 server-provisioned rooms")
            }
            val declared = if (jazz.has("worker_count")) jazz.optInt("worker_count", -1) else rooms.length()
            if (declared != rooms.length()) {
                throw IllegalArgumentException("Jazz worker_count does not match worker_rooms (${rooms.length()} rooms)")
            }
            val links = HashSet<String>()
            for (index in 0 until rooms.length()) {
                val room = rooms.optJSONObject(index)
                    ?: throw IllegalArgumentException("Jazz worker_rooms[$index] is invalid")
                val joinLink = room.optString("join_link", "").trim()
                val connectorUrl = room.optString("connector_url", "").trim()
                if (joinLink.isEmpty() || connectorUrl.isEmpty() || !links.add(joinLink)) {
                    throw IllegalArgumentException("Jazz worker_rooms[$index] is incomplete or duplicated")
                }
            }
            rooms.length()
        } else {
            // A legacy Jazz invite is exactly one worker slot. A worker_count
            // field without worker_rooms does not create server-side bridges.
            if (jazz.optString("join_link", "").trim().isEmpty()) {
                throw IllegalArgumentException("Jazz provider data has no server-provisioned join_link")
            }
            1
        }
        if (roomCount < requestedWorkers) {
            throw IllegalArgumentException(
                "Jazz has $roomCount provisioned room(s), but ToTS --n $requestedWorkers requires $requestedWorkers. " +
                    "Create a new ToTS config through the server API with provider_data.jazz.worker_count=$requestedWorkers; " +
                    "do not change worker_count manually."
            )
        }
    }

    /// Привязка MAX: группа, выбранная в WebView. Сессия MAX остаётся в
    /// WebView, поэтому токен здесь не читается и ядру не передаётся.
    private fun readMaxBinding(): String? {
        val file = File(appDir, "max-binding.json")
        if (!file.isFile) return null
        return try {
            val value = JSONObject(file.readText())
            val group = value.optString("group_id").trim().ifEmpty {
                value.optString("group_url").trim().removeSuffix("/")
                    .removePrefix("https://web.max.ru/")
            }
            val digits = group.removePrefix("-")
            if (digits.isEmpty() || !digits.all(Char::isDigit)) null else "-$digits"
        } catch (_: Exception) {
            null
        }
    }

    private fun buildTotsRuntime(rawLink: String, settings: JSONObject): JSONObject {
        // Keep the native Android core responsible for decoding/validating the
        // effective tots:// config. This tracks upstream ToTS more closely than
        // expanding the URI into a long set of legacy CLI flags ourselves.
        val parsed = parseTots(rawLink)
        val cfg = JSONObject(parsed.getJSONObject("totsConfig").toString())
        val rawPrimary = cfg.optString("provider", "vk").trim().ifEmpty { "vk" }
        val primaryFromConfig = when (rawPrimary) {
            "workspace", "vk-teams", "myteam" -> "vk-workspace"
            else -> rawPrimary
        }
        data class ProviderSetting(
            val name: String,
            val enabledKey: String?,
            val percentKey: String?,
            val defaultPercent: Int,
        )
        val providers = listOf(
            ProviderSetting("vk-workspace", "totsVkWorkspaceEnabled", "totsVkWorkspacePercent", 100),
            ProviderSetting("mine-turns", null, null, if (primaryFromConfig == "mine-turns") 100 else 0),
            ProviderSetting("telemost", null, null, if (primaryFromConfig == "telemost") 100 else 0),
            ProviderSetting("vk", "totsVkEnabled", "totsVkPercent", 100),
            ProviderSetting("jazz", "totsJazzEnabled", "totsJazzPercent", 0),
            ProviderSetting("ya-docs", "totsYaDocsEnabled", "totsYaDocsPercent", 0),
            ProviderSetting("mail-docs", "totsMailDocsEnabled", "totsMailDocsPercent", 0),
            ProviderSetting("wb-chat", "totsWbChatEnabled", "totsWbChatPercent", 100),
            ProviderSetting("max", "totsMaxEnabled", "totsMaxPercent", 100),
            ProviderSetting("cups", "totsCupsEnabled", "totsCupsPercent", 0),
            ProviderSetting("dion", "totsDionEnabled", "totsDionPercent", 0),
        )
        val rawProviderData = JSONObject((cfg.optJSONObject("provider_data") ?: JSONObject()).toString())
        val isKeyedProviderData = providers.any { rawProviderData.has(it.name) }
        val providerData = if (isKeyedProviderData) {
            rawProviderData
        } else {
            // ToTS still accepts old single-provider configs. Normalize them to
            // the new keyed provider_data shape before applying LaLune overrides.
            JSONObject().apply { put(primaryFromConfig, rawProviderData) }
        }

        if (primaryFromConfig == "vk-workspace" || providerData.has("vk-workspace")) {
            providerData.put("vk-workspace", JSONObject())
        }

        fun overrideProvider(name: String, key: String) {
            val text = settings.optString(key, "").trim()
            if (text.isNotEmpty()) {
                val value = try { JSONObject(text) } catch (_: Exception) {
                    throw IllegalArgumentException("$name provider data is not valid JSON")
                }
                providerData.put(name, value)
            }
        }
        overrideProvider("jazz", "totsJazzData")
        overrideProvider("ya-docs", "totsYaDocsData")
        overrideProvider("mail-docs", "totsMailDocsData")
        overrideProvider("cups", "totsCupsData")
        overrideProvider("dion", "totsDionData")

        // MAX: аккаунт и группа привязываются один раз (WebView), затем сессия
        // переиспользуется. Без привязки провайдер просто не включается.
        if (providerData.has("max") && settings.optBoolean("totsMaxEnabled", true)) {
            // Группа приходит из привязки, сделанной кнопкой в настройках.
            // Токен MAX остаётся в WebView и ядру не передаётся.
            val group = readMaxBinding()
                ?: throw IllegalArgumentException("MAX не привязан: нажмите «Привязать» в настройках ToTS")
            providerData.put("max", JSONObject().put("group_id", group))
        } else {
            providerData.remove("max")
        }

        // Dion: назначение TURN получается приложением (WebView) до подключения
        // и передаётся ядру через TOTS_DION_TURN_FILE, поэтому провайдер несёт
        // только настройки аккаунта.
        if (providerData.has("dion") && settings.optBoolean("totsDionEnabled", false)) {
            val dion = JSONObject((providerData.optJSONObject("dion") ?: JSONObject()).toString())
            if (settings.optBoolean("totsDionUseSrtp", false)) {
                dion.put("use_srtp", true)
            }
            val customTurn = settings.optString("totsDionCustomTurn", "").trim()
            if (customTurn.isNotEmpty()) {
                dion.put("custom_turn_server", customTurn)
            }
            providerData.put("dion", dion)
        } else {
            providerData.remove("dion")
        }

        // ToTS treats every configured provider as a possible fallback. Remove
        // disabled providers *after* applying overrides so a stale override
        // cannot silently re-enable a provider that the user switched off.
        providers.filter { it.enabledKey != null && !settings.optBoolean(it.enabledKey, true) }
            .forEach { providerData.remove(it.name) }

        if (settings.optBoolean("totsVkEnabled", true)) {
            var links = settings.optString("totsVkCallLinks", "")
                .split(Regex("[\\s,+;]+"))
                .map { it.trim() }.filter { it.isNotEmpty() }
                .map { value ->
                    if (value.startsWith("https://") || value.startsWith("http://")) value
                    else "https://vk.ru/call/join/$value"
                }
            if ((primaryFromConfig !in listOf("telemost", "wb-chat", "vk-workspace") || providerData.has("vk")) &&
                settings.optString("totsVkAuthMode", "manual") == "autoApi") {
                val token = readVkToken() ?: throw IllegalArgumentException("Auto API requires VK token")
                val workers = settings.optInt("totsWorkers", 1).coerceIn(1, 256)
                val count = callCountForWorkers(
                    workers,
                    settings.optInt("autoApiWorkers", DEFAULT_AUTO_API_WORKERS),
                )
                val generated = mutableListOf<String>()
                for (slot in 0 until count) {
                    if (slot > 0) Thread.sleep(if (count <= 4) 80L else 202L)
                    val (callId, hash, errCode) = startVkCall(token)
                    if (hash.isNotEmpty()) {
                        activeCallIds.add(callId)
                        generated += "https://vk.ru/call/join/$hash"
                    } else if (errCode in listOf(4, 5, 27, 28)) {
                        throw IllegalArgumentException("VK token invalid")
                    }
                }
                if (generated.isEmpty()) throw IllegalArgumentException("Auto API could not create any VK calls")
                links = generated
            }
            if (links.isNotEmpty()) {
                val vk = JSONObject((providerData.optJSONObject("vk") ?: JSONObject()).toString())
                vk.put("vk_call_links", JSONArray(links))
                providerData.put("vk", vk)
            }
        }

        if (settings.optBoolean("totsJazzEnabled", true) && providerData.has("jazz")) {
            val jazz = JSONObject((providerData.optJSONObject("jazz") ?: JSONObject()).toString())
            val workers = settings.optInt("totsWorkers", 1).coerceIn(1, 256)
            validateJazzWorkerCapacity(jazz, workers)
            val roomName = if (settings.optBoolean("totsJazzRandomName", true)) {
                val names = listOf(
                    "Иван", "Владимир", "Алексей", "Михаил", "Александр", "Дмитрий",
                    "Николай", "Сергей", "Андрей", "Павел", "Мария", "Анна",
                    "Елена", "Ольга", "Наталья", "Ирина", "Дарья", "София",
                )
                names[(System.nanoTime().ushr(4) % names.size).toInt()]
            } else settings.optString("totsJazzRoomName", "").trim()
            if (roomName.isNotEmpty()) jazz.put("name", roomName)
            providerData.put("jazz", jazz)
        }

        val available = providers.filter { providerData.has(it.name) }
        require(available.isNotEmpty()) { "ToTS: no enabled provider data" }
        if (providerData.has("wb-chat")) {
            require(File(appDir, "session.wb-session").isFile) { "Войдите в ВБ Чат или импортируйте сессию в настройках ToTS" }
        }
        var primary = primaryFromConfig
        if (available.none { it.name == primary }) primary = available.first().name

        val rawWeights = available.map { provider ->
            (provider.percentKey?.let { settings.optInt(it, provider.defaultPercent) }
                ?: provider.defaultPercent).coerceIn(0, 100)
        }
        val sum = rawWeights.sum()
        val weights = JSONObject()
        var cumulative = 0
        available.forEachIndexed { index, provider ->
            val previous = cumulative
            cumulative += rawWeights[index]
            val percent = if (sum == 0) {
                if (provider.name == primary) 100 else 0
            } else {
                cumulative * 100 / sum - previous * 100 / sum
            }
            weights.put(provider.name, percent)
        }

        val peer = cfg.optString("peer", "").trim()
        val webrtcPort = cfg.optInt("webrtc_port", 0)
        val turnPort = cfg.optInt("turn_port", 0)
        val password = cfg.optString("password", "")
        val deviceId = cfg.optString("device_id", "").trim()
        require(peer.isNotEmpty() && webrtcPort > 0 && turnPort > 0 && password.length >= 8 && deviceId.isNotEmpty()) {
            "ToTS config is missing or has invalid connection fields"
        }
        try { java.util.UUID.fromString(deviceId) } catch (_: Exception) {
            throw IllegalArgumentException("ToTS config has invalid device_id")
        }

        val mtu = cfg.optInt("mtu", settings.optInt("totsMtu", 1200)).coerceIn(576, 1400)
        val virtualIp = totsVirtualIpFromConfig(cfg) ?: totsVirtualIp(deviceId)
        cfg.put("provider", primary)
        cfg.put("provider_data", providerData)
        cfg.put("mtu", mtu)
        val effectiveLink = "tots://" + Base64.encodeToString(
            cfg.toString().toByteArray(Charsets.UTF_8),
            Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING,
        )

        val args = JSONArray().apply {
            put("--config"); put(effectiveLink)
            put("--n"); put(settings.optInt("totsWorkers", 1).coerceIn(1, 256).toString())
            put("--workers_percent")
            put(weights.toString())
            if (settings.optBoolean("totsRelayOnly", false)) put("--relay-only")
        }

        return JSONObject().apply {
            put("protocol", PROTO_TOTS)
            // Current ToTS Android requires VpnService to configure the same
            // virtual IPv4 address carried by the server-issued tots:// config.
            // Older links did not expose it, so retain the legacy deterministic
            // 10.77/16 derivation only as a compatibility fallback.
            put("virtualIp", virtualIp)
            put("mtu", mtu)
            put("args", args)
        }
    }

    private fun totsVirtualIpFromConfig(cfg: JSONObject): String? {
        val keys = listOf(
            "virtual_ip", "virtualIp", "virtual_ipv4", "virtualIpv4",
            "tun_ip", "tunIp", "vpn_ip", "vpnIp", "client_ip", "clientIp",
        )
        for (key in keys) {
            val raw = cfg.optString(key, "").trim().substringBefore('/').trim()
            val parts = raw.split('.')
            if (parts.size == 4 && parts.all { part ->
                    part.isNotEmpty() && part.all { ch -> ch.isDigit() } &&
                        part.toIntOrNull()?.let { it in 0..255 } == true
                }) {
                return raw
            }
        }
        return null
    }

    private fun totsVirtualIp(deviceId: String): String {
        val uuid = java.util.UUID.fromString(deviceId)
        val raw = java.nio.ByteBuffer.allocate(16)
            .putLong(uuid.mostSignificantBits).putLong(uuid.leastSignificantBits).array()
        val digest = MessageDigest.getInstance("SHA-256").digest(raw)
        val a = 1 + ((digest[0].toInt() and 0xff) % 253)
        val b = 1 + ((digest[1].toInt() and 0xff) % 253)
        return "10.77.$a.$b"
    }

    private fun downloadExternalHashes(publicUrl: String): String {
        val key = publicUrl.trim()
        val lower = key.lowercase(Locale.US)
        require(lower.startsWith("https://disk.yandex.ru/") || lower.startsWith("https://disk.yandex.com/")) {
            "external hashes must use a public https://disk.yandex.ru/d/... link"
        }

        fun open(url: String, readTimeout: Int): HttpURLConnection {
            val conn = URL(url).openConnection() as HttpURLConnection
            conn.instanceFollowRedirects = true
            conn.connectTimeout = 15_000
            conn.readTimeout = readTimeout
            conn.setRequestProperty("User-Agent", CoreManager.UA_BROWSER)
            conn.setRequestProperty("Accept", "application/json, application/zip, */*")
            return conn
        }

        val apiUrl = "https://cloud-api.yandex.net/v1/disk/public/resources/download?public_key=" +
            URLEncoder.encode(key, "UTF-8")
        val directUrl = open(apiUrl, 20_000).let { conn ->
            try {
                val code = conn.responseCode
                val stream = if (code in 200..299) conn.inputStream else conn.errorStream
                val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
                if (code !in 200..299) throw IllegalArgumentException("Yandex Disk API HTTP $code")
                JSONObject(text).optString("href", "").trim().also { href ->
                    require(href.startsWith("https://", ignoreCase = true)) {
                        "Yandex Disk did not return a secure download URL"
                    }
                }
            } finally {
                conn.disconnect()
            }
        }

        val tmp = File(appDir, "external-hashes.zip.tmp")
        try {
            val conn = open(directUrl, 60_000)
            try {
                val code = conn.responseCode
                if (code !in 200..299) throw IllegalArgumentException("hash archive HTTP $code")
                val declared = conn.contentLengthLong
                val maxArchive = 32L * 1024L * 1024L
                if (declared > maxArchive) throw IllegalArgumentException("hash archive is too large")
                conn.inputStream.use { input ->
                    tmp.outputStream().use { output ->
                        val buffer = ByteArray(16 * 1024)
                        var total = 0L
                        while (true) {
                            val n = input.read(buffer)
                            if (n <= 0) break
                            total += n
                            if (total > maxArchive) throw IllegalArgumentException("hash archive is too large")
                            output.write(buffer, 0, n)
                        }
                    }
                }
            } finally {
                conn.disconnect()
            }

            val text = ZipFile(tmp).use { zip ->
                val entry = zip.entries().asSequence().firstOrNull { entry ->
                    !entry.isDirectory && entry.name.replace('\\', '/').substringAfterLast('/').equals("hashes.txt", ignoreCase = true)
                } ?: throw IllegalArgumentException("hashes.txt not found in ZIP")
                if (entry.size > 1024L * 1024L) throw IllegalArgumentException("hashes.txt is too large")
                zip.getInputStream(entry).bufferedReader(Charsets.UTF_8).use { reader ->
                    val value = reader.readText()
                    if (value.length > 1024 * 1024) throw IllegalArgumentException("hashes.txt is too large")
                    value
                }
            }

            val hashes = text
                .replace('\r', ',').replace('\n', ',').replace('\t', ',').replace(' ', ',').replace('+', ',')
                .split(',')
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .distinct()
                .take(6)
            require(hashes.isNotEmpty()) { "hashes.txt does not contain hashes" }
            return hashes.joinToString(",")
        } finally {
            try { tmp.delete() } catch (_: Exception) {}
        }
    }

    private fun markVpnConnecting() {
        vpnConnected = false
        vpnState = "connecting"
        vpnMessage = "Подключение"
        emit(
            "status",
            JSONObject().put("connected", false).put("state", vpnState).put("message", vpnMessage)
        )
    }

    fun onVpnPermissionGranted() {
        addLog("[VPN] permission granted, starting service")
        startVpnService()
    }

    fun onVpnPermissionDenied() {
        pendingVpnDns = null
        addLog("[VPN] permission denied")
        vpnConnected = false
        vpnState = "error"
        vpnMessage = "Нет разрешения VPN"
        emit(
            "status",
            JSONObject().put("connected", false).put("state", vpnState).put("message", vpnMessage)
        )
    }

    @Volatile private var pendingVpnDns: String? = null

    private fun startVpnService(): Boolean {
        val i = Intent(context, LaLuneVpnService::class.java).apply {
            action = "START"
            putExtra(LaLuneVpnService.EXTRA_PROFILE_DNS, pendingVpnDns)
        }
        pendingVpnDns = null
        addLog("[VPN] starting LaLuneVpnService")
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(i)
            } else {
                context.startService(i)
            }
            return true
        } catch (e: Exception) {
            addLog("[VPN] failed to start service: ${e.javaClass.simpleName}: ${e.message.orEmpty()}")
            vpnConnected = false
            vpnState = "error"
            vpnMessage = "Не удалось запустить VPN-сервис"
            emit(
                "status",
                JSONObject().put("connected", false).put("state", vpnState).put("message", vpnMessage)
            )
            return false
        }
    }

    private fun vpnDisconnect(sendStop: Boolean = true, temporary: Boolean = false): Pair<Int, String> {
        if (sendStop) {
            val i = Intent(context, LaLuneVpnService::class.java).apply { action = "STOP" }
            try { context.startService(i) } catch (_: Exception) {}
        }
        coreManager?.stopCore()
        try { totsRuntimeFile.delete() } catch (_: Exception) {}
        stopSocks5()
        vpnConnected = false
        vpnState = "disconnected"
        vpnMessage = ""
        emit(
            "status",
            JSONObject().put("connected", false).put("state", vpnState).put("message", vpnMessage)
        )
        addLog("[VPN] disconnect")
        if (!temporary) luaRuntime?.onDisconnect()
        return 200 to jsonOk("ok" to true)
    }

    /** Запускает SOCKS5 на свободном порту. */
    private fun startSocks5() {
        if (socks5Server != null) { addLog("[PROXY] already running"); return }
        try {
            val server = Socks5Server(0) { line -> addLog(line) }
            val port = server.start()
            socks5Server = server
            socks5Port = port
            addLog("[PROXY] SOCKS5 listening on 0.0.0.0:$port")
        } catch (e: Exception) {
            addLog("[PROXY] failed to start: ${e.message}")
        }
    }

    private fun stopSocks5() {
        try { socks5Server?.stop() } catch (_: Exception) {}
        socks5Server = null
        socks5Port = 0
    }

    private fun vkLogin(): Pair<Int, String> {
        if (vkLoginInProgress) return 200 to jsonOk(
            "ok" to true, "needsUi" to false, "message" to "already in progress"
        )
        val act = activity ?: return 500 to jsonErr("activity not attached")
        vkLoginInProgress = true
        vkLoginMessage = "Открываю окно авторизации..."
        addLog("[VK] opening WebView...")

        mainHandler.post {
            val fetcher = VkWebViewFetcher(
                activity = act,
                onSuccess = { token ->
                    vkLoginInProgress = false
                    vkLoginMessage = ""
                    saveVkToken(token)
                    addLog("[VK] token received successfully")
                    emit("progress", JSONObject().apply {
                        put("kind", "vk_token"); put("percent", 100)
                    })
                },
                onError = { message ->
                    vkLoginInProgress = false
                    vkLoginMessage = message
                    addLog("[VK] error: $message")
                    emit("error", JSONObject().put("message", "VK: $message"))
                },
            )
            currentVkFetcher = fetcher
            fetcher.start()
        }
        return 200 to jsonOk("ok" to true, "needsUi" to false)
    }

    private fun readDionState(): JSONObject {
        val dionSessionFile = File(appDir, "dion-session.json")
        val dionTurnFile = File(appDir, "dion-turn.json")
        val hasSession = dionSessionFile.exists()
        var authId = ""
        var expiresAt = 0L
        if (hasSession) {
            try {
                val json = JSONObject(dionSessionFile.readText())
                authId = json.optString("authorization_id", "")
                expiresAt = json.optLong("expires_at", 0)
            } catch (_: Exception) {}
        }
        val now = System.currentTimeMillis() / 1000
        val isValid = hasSession && authId.isNotEmpty() && expiresAt > now
        return JSONObject().apply {
            put("hasSession", isValid)
            put("hasTurn", dionTurnFile.isFile)
            put("fetching", dionLoginInProgress)
            put("progress", if (isValid) 100 else if (dionLoginInProgress) 40 else 0)
            put("message", if (isValid) "Dion session active"
                else if (dionLoginInProgress) dionLoginMessage else "")
            put("authorizationId", authId)
        }
    }

    private fun dionLogin(body: String): Pair<Int, String> {
        if (dionLoginInProgress) return 200 to jsonOk(
            "ok" to true, "needsUi" to false, "message" to "already in progress"
        )
        val act = activity ?: return 500 to jsonErr("activity not attached")
        dionLoginInProgress = true
        dionLoginMessage = "Открываю окно авторизации Dion..."
        addLog("[DION] opening WebView...")

        mainHandler.post {
            val requestPeer = runCatching { JSONObject(body) }.getOrNull()
            val requesterPeer = (requestPeer?.optString("peer") ?: "").substringBefore(':')
            val fetcher = DionWebViewFetcher(
                activity = act,
                context = context,
                peer = requesterPeer,
                onSuccess = { result ->
                    dionLoginInProgress = false
                    dionLoginMessage = ""
                    // Save Dion session
                    val dionSessionFile = File(appDir, "dion-session.json")
                    val sessionJson = JSONObject().apply {
                        put("authorization_id", result.authorizationId)
                        put("token", result.token)
                        put("expires_at", System.currentTimeMillis() / 1000 + result.expiresIn)
                        put("user_id", result.userId)
                    }
                    dionSessionFile.writeText(sessionJson.toString())
                    addLog("[DION] session saved successfully")
                    emit("progress", JSONObject().apply {
                        put("kind", "dion_auth"); put("percent", 100)
                    })
                },
                onError = { message ->
                    dionLoginInProgress = false
                    dionLoginMessage = message
                    addLog("[DION] error: $message")
                    emit("error", JSONObject().put("message", "DION: $message"))
                },
            )
            currentDionFetcher = fetcher
            fetcher.start()
        }
        return 200 to jsonOk("ok" to true, "needsUi" to false)
    }

    private fun vkCallsStart(body: String): Pair<Int, String> {
        val token = readVkToken() ?: return 400 to jsonErr("no VK token")
        return try {
            val b = JSONObject(body)
            val s = loadSettings()
            val workers = b.optInt("workers", s.optInt("workers", DEFAULT_WORKERS))
            val aw = b.optInt("autoApiWorkers",
                s.optInt("autoApiWorkers", DEFAULT_AUTO_API_WORKERS))
            val count = callCountForWorkers(workers, aw)
            val hashes = JSONArray(); val callIds = JSONArray()

            for (slot in 0 until count) {
                if (slot > 0) Thread.sleep(if (count <= 4) 80L else 202L)
                val (callId, hash, errCode) = startVkCall(token)
                if (hash.isNotEmpty()) {
                    hashes.put(hash); callIds.put(callId); activeCallIds.add(callId)
                } else if (errCode in listOf(4, 5, 27, 28)) {
                    return 401 to jsonErr("VK token invalid")
                }
            }

            if (hashes.length() == 0) 500 to jsonErr("no calls created")
            else 200 to jsonOk("hashes" to hashes, "callIds" to callIds)
        } catch (e: Exception) { 500 to jsonErr(e.message ?: "vk calls failed") }
    }

    private fun callCountForWorkers(workers: Int, aw: Int): Int {
        val aw2 = if (aw <= 0) DEFAULT_AUTO_API_WORKERS else aw
        val w2 = if (workers <= 0) DEFAULT_WORKERS else workers
        val count = kotlin.math.ceil(w2.toDouble() / aw2.toDouble()).toInt()
        return count.coerceIn(1, 6)
    }

    private fun startVkCall(token: String): Triple<String, String, Int> {
        return try {
            val conn = URL(VK_API_BASE + "calls.start").openConnection() as HttpURLConnection
            conn.requestMethod = "POST"; conn.doOutput = true
            conn.connectTimeout = 8000; conn.readTimeout = 8000
            conn.setRequestProperty("Authorization", "Bearer $token")
            conn.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
            conn.setRequestProperty("User-Agent",
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
            conn.outputStream.use { it.write("v=$VK_API_VERSION".toByteArray()) }

            val resp = BufferedReader(InputStreamReader(conn.inputStream)).readText()
            val j = JSONObject(resp)
            if (j.has("error")) {
                val err = j.getJSONObject("error")
                Triple("", "", err.optInt("error_code", 0))
            } else {
                val r = j.getJSONObject("response")
                val callId = r.optString("call_id", "")
                val okLink = r.optString("ok_join_link", "")
                val joinLink = r.optString("join_link", "")
                val hash = if (okLink.isNotEmpty()) okLink else joinLink.substringAfterLast('/')
                Triple(callId, hash, 0)
            }
        } catch (_: Exception) { Triple("", "", -1) }
    }

    private fun jsonOk(vararg pairs: Pair<String, Any?>): String {
        val o = JSONObject()
        for ((k, v) in pairs) o.put(k, v ?: JSONObject.NULL)
        return o.toString()
    }

    private fun jsonErr(msg: String) = JSONObject().apply { put("error", msg) }.toString()

    private fun queryParam(query: String, key: String): String? {
        if (query.isEmpty()) return null
        for (kv in query.split("&")) {
            val idx = kv.indexOf('=')
            if (idx > 0 && kv.substring(0, idx) == key) {
                return URLDecoder.decode(kv.substring(idx + 1), "UTF-8")
            }
        }
        return null
    }
}
