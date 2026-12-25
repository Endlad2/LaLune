// SPDX-License-Identifier: Apache-2.0
//
// MainActivity: поднимает Backend, подключает Flutter UI поверх,
// отвечает за VPN-permission и notification-permission.
//
// Backend запускает и перезапускает ТОЛЬКО этот класс (единственный владелец):
//  * ensureBackend() — single-flight (Mutex) и идемпотентный;
//  * startup grace — пока backend стартует, перезапуск не нужен;
//  * exponential backoff между перезапусками;
//  * Dart-watchdog только наблюдает за /ping и не перезапускает backend.
//
// ВАЖНО: Backend и LaLuneVpnService теперь в ТОМ ЖЕ package
// (com.lalune.lalune), а не в com.lalune.lalune.<sub>.

package com.lalune.lalune

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

class MainActivity : FlutterActivity() {

    companion object {
        private const val TAG = "LaLune-MainActivity"
        private const val CHANNEL = "com.lalune/native"
        private const val REQ_VPN = 101
        private const val REQ_NOTIFICATIONS = 102

        private const val WATCHDOG_INTERVAL_MS = 3000L
        // Сколько ждём готовности только что запущенного backend, прежде чем
        // считать его зависшим.
        private const val STARTUP_GRACE_MS = 20_000L
        private const val BACKOFF_BASE_MS = 3_000L
        private const val BACKOFF_MAX_MS = 60_000L

        // Backend живёт на уровне процесса: пересозданная Activity (поворот,
        // swipe из recents) подхватывает его, а не пытается занять порт заново.
        @Volatile private var sharedBackend: Backend? = null
        @Volatile private var backendStartedAt = 0L
        @Volatile private var restartCount = 0
        @Volatile private var lastRestartAt = 0L
        // Подряд идущие неудачные /ping у уже ГОТОВОГО backend. Один сбой
        // (GC, пауза CPU, разморозка процесса) не повод для перезапуска.
        @Volatile private var pingFailures = 0
        private const val PING_FAILURES_BEFORE_RESTART = 3
        private const val PING_TIMEOUT_MS = 3000
        private val backendMutex = Mutex()

        /**
         * Запускает (или проверяет) backend без Activity.
         *
         * Нужно Quick Settings плитке: система создаёт её сервис в процессе
         * приложения, но Activity может отсутствовать. Возвращает текущий
         * backend после готовности; плитка вызывает его напрямую.
         */
        internal suspend fun backendForQuickSettings(context: Context): Backend? {
            val app = context.applicationContext
            ensureBackendImpl(app, null, "tile")
            // HTTP-сервер поднимается в отдельном потоке и может ещё
            // освобождать порт после перезапуска: ждём готовности, а не
            // считаем первый же отказ окончательным.
            repeat(20) {
                val backend = sharedBackend
                if (backend?.httpReady == true) return backend
                delay(250)
            }
            return null
        }

        /**
         * Проверка живости HTTP-сервера. Вынесена в companion: её используют и
         * Activity-watchdog и Flutter через method channel.
         */
        fun isBackendAlive(context: Context): Boolean {
            var conn: HttpURLConnection? = null
            val port = Backend.portFor(context.packageName)
            return try {
                conn = URL("http://127.0.0.1:$port/ping").openConnection() as HttpURLConnection
                conn.connectTimeout = PING_TIMEOUT_MS
                conn.readTimeout = PING_TIMEOUT_MS
                conn.requestMethod = "GET"
                if (conn.responseCode !in 200..299) return false
                val body = conn.inputStream.bufferedReader().use { it.readText() }
                val pkg = JSONObject(body).optString("package", "")
                pkg.isEmpty() || pkg == context.packageName
            } catch (_: Exception) {
                false
            } finally {
                try { conn?.disconnect() } catch (_: Exception) {}
            }
        }

        /**
         * Общая реализация запуска/перезапуска backend.
         *
         * `activity` может быть null (плитка Quick Settings): тогда backend
         * стартует без привязки к экрану, а VPN-согласие запрашивает сама
         * плитка.
         */
        private suspend fun ensureBackendImpl(context: Context, activity: Activity?, reason: String) {
            if (!backendMutex.tryLock()) {
                Log.d(TAG, "ensureBackend($reason): busy, skip")
                return
            }
            try {
                val now = SystemClock.elapsedRealtime()
                var current = sharedBackend

                if (current != null) {
                    if (current.httpReady && isBackendAlive(context)) {
                        if (restartCount != 0) Log.i(TAG, "backend recovered after $restartCount restart(s)")
                        if (pingFailures != 0) Log.i(TAG, "ping recovered after $pingFailures failure(s), no restart needed")
                        restartCount = 0
                        pingFailures = 0
                        if (activity != null) current.attachActivity(activity)
                        return
                    }
                    if (current.httpReady) {
                        // Готовый backend не ответил: перезапускаем только после
                        // нескольких неудач подряд, а не по одному таймауту.
                        pingFailures++
                        if (pingFailures < PING_FAILURES_BEFORE_RESTART) {
                            Log.w(TAG, "ping failed ($pingFailures/$PING_FAILURES_BEFORE_RESTART), waiting")
                            return
                        }
                        // Сервер жив (accept-цикл работает), просто не ответил: это
                        // типично для энергосбережения/выключенного экрана. Перезапуск
                        // оборвал бы работающий VPN, поэтому в этих случаях не трогаем.
                        val screenOn = (context.getSystemService(Context.POWER_SERVICE) as? android.os.PowerManager)
                            ?.isInteractive ?: true
                        if (LaLuneVpnService.snapshotConnected || !screenOn) {
                            if (pingFailures == PING_FAILURES_BEFORE_RESTART) {
                                Log.w(
                                    TAG,
                                    "ping failing but server is up; no restart " +
                                        "(vpn=${LaLuneVpnService.snapshotConnected}, screenOn=$screenOn)"
                                )
                            }
                            return
                        }
                    }
                    val age = now - backendStartedAt
                    if (current.httpError.isEmpty() && !current.httpReady && age < STARTUP_GRACE_MS) {
                        Log.d(TAG, "ensureBackend($reason): starting, ${age}ms < grace")
                        return
                    }
                    // Backoff: 3s, 6s, 12s ... 60s между попытками.
                    val wait = minOf(BACKOFF_MAX_MS, BACKOFF_BASE_MS shl minOf(restartCount, 5))
                    if (now - lastRestartAt < wait) {
                        Log.d(TAG, "ensureBackend($reason): backoff ${wait}ms")
                        return
                    }
                    Log.w(
                        TAG,
                        "backend not healthy (reason=$reason ready=${current.httpReady} " +
                            "err='${current.httpError}', restart #${restartCount + 1})"
                    )
                    try { current.stop() } catch (e: Exception) {
                        Log.w(TAG, "stop failed: ${e.message}")
                    }
                    restartCount++
                    pingFailures = 0
                    lastRestartAt = now
                }

                Log.i(TAG, "starting backend (reason=$reason, port=${Backend.portFor(context.packageName)})")
                val fresh = Backend(context.applicationContext)
                if (activity != null) fresh.attachActivity(activity)
                fresh.run()
                sharedBackend = fresh
                backendStartedAt = SystemClock.elapsedRealtime()
            } catch (e: Exception) {
                Log.e(TAG, "ensureBackend($reason) failed: ${e.message}", e)
            } finally {
                backendMutex.unlock()
            }
        }
    }

    private var methodChannel: MethodChannel? = null
    private var configLinkChannel: MethodChannel? = null
    private var soarChannel: MethodChannel? = null
    private val soarImports = mutableMapOf<Int, Long>()
    private var soarChannelClosed = false

    @Synchronized
    private fun startSoarImport(config: String): Int {
        require(!soarChannelClosed && config.length in 2..65536 && soarImports.size < 4)
        val handle = SoarNative.start(config, 0)
        check(handle != 0L)
        val port = SoarNative.port(handle)
        if (port !in 1..65535 || port in soarImports) {
            SoarNative.stop(handle)
            error("Invalid Soar listener")
        }
        soarImports[port] = handle
        return port
    }

    @Synchronized
    private fun stopSoarImport(port: Int) {
        soarImports.remove(port)?.let(SoarNative::stop)
    }

    private fun closeSoarImports() {
        val handles = synchronized(this) {
            soarChannelClosed = true
            soarImports.values.toList().also { soarImports.clear() }
        }
        if (handles.isNotEmpty()) {
            Thread({ handles.forEach(SoarNative::stop) }, "lalune-soar-cleanup").start()
        }
    }

    private var configLinkReady = false
    private var pendingConfigLink: String? = null

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action != Intent.ACTION_VIEW || intent.data?.scheme != "lalune") return
        val link = intent.dataString ?: return
        if (configLinkReady) {
            configLinkChannel?.invokeMethod("open", link)
        } else {
            pendingConfigLink = link
        }
    }
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private var watchdogJob: Job? = null

    private val apiPort: Int get() = Backend.portFor(packageName)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        configureSystemBars()
        Log.i(TAG, "onCreate pkg=$packageName apiPort=$apiPort")

        sharedBackend?.attachActivity(this)
        requestNotificationPermissionIfNeeded()
        startApiWatchdog()
    }

    private fun configureSystemBars() {
        val window = window
        // Android 15+ draws edge-to-edge and ignores the navigation-bar color
        // in some launchers. Keep the Flutter background behind the system bar
        // and force light navigation icons so three-button navigation stays
        // readable (Android 17 report: white icons on a light strip).
        window.navigationBarColor = Color.BLACK
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= 35) {
            WindowCompat.setDecorFitsSystemWindows(window, false)
        }
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.isAppearanceLightNavigationBars = false
        controller.isAppearanceLightStatusBars = false
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        synchronized(this) { soarChannelClosed = false }
        soarChannel = MethodChannel(
            messenger, "lalune/soar", io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "startSocks" -> {
                        val config = call.argument<String>("config")
                        if (config == null) {
                            result.error("invalid_config", "Invalid Soar configuration", null)
                        } else {
                            runCatching { startSoarImport(config) }.fold(
                                { result.success(it) },
                                { result.error("soar_start_failed", "Could not start Soar SOCKS5", null) }
                            )
                        }
                    }
                    "stopSocks" -> {
                        call.argument<Int>("port")?.let(::stopSoarImport)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        configLinkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.lalune/config-links"
        )
        configLinkChannel?.setMethodCallHandler { call, result ->
            if (call.method == "takeInitial") {
                val launchLink = intent?.takeIf {
                    it.action == Intent.ACTION_VIEW && it.data?.scheme == "lalune"
                }?.dataString
                result.success(pendingConfigLink ?: launchLink)
                pendingConfigLink = null
                configLinkReady = true
            } else {
                result.notImplemented()
            }
        }
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "readSavedServers", "writeSavedServers" -> {
                    try {
                        if (call.method == "readSavedServers") {
                            result.success(ServerVault.read(applicationContext))
                        } else {
                            ServerVault.write(applicationContext, requireNotNull(call.argument<String>("servers")))
                            result.success(null)
                        }
                    } catch (_: Exception) {
                        result.error("server_vault", "Не удалось открыть защищённое хранилище серверов", null)
                    }
                }
                "startServerInstallForeground" -> {
                    try {
                        ContextCompat.startForegroundService(this, Intent(this, ServerInstallService::class.java))
                        result.success(null)
                    } catch (error: Exception) {
                        result.error("foreground_start", "Не удалось запустить фоновую установку", null)
                    }
                }
                "updateServerInstallForeground", "finishServerInstallForeground" -> {
                    val percent = call.argument<Int>("percent") ?: 0
                    val status = call.argument<String>("status").orEmpty()
                    val service = ServerInstallService.active
                    if (call.method == "finishServerInstallForeground") {
                        if (service != null) service.finish(percent, status)
                        else stopService(Intent(this, ServerInstallService::class.java))
                    } else {
                        service?.update(percent, status)
                    }
                    result.success(null)
                }
                "killSwitch" -> {
                    (call.arguments as? Boolean)?.let { LaLuneVpnService.setKillSwitch(this, it) }
                    result.success(LaLuneVpnService.killSwitch(this))
                }
                "getApiPort" -> result.success(apiPort)
                "isBackendAlive" -> {
                    scope.launch {
                        val alive = isBackendAlive(applicationContext)
                        runOnUiThread { result.success(alive) }
                    }
                }
                // Запрос из Dart идёт в тот же single-flight путь, что и
                // собственный watchdog: повторные вызовы безопасны.
                "restartBackend", "ensureBackend" -> {
                    scope.launch { ensureBackend("dart") }
                    result.success(true)
                }
                "keepScreenOn" -> {
                    // Не даём экрану гаснуть на время установки на роутер.
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    runOnUiThread {
                        if (enabled) {
                            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    result.success(true)
                }
                "openWbChat" -> openWbChat(call.arguments as? String, result)
                // Постоянная страница ВБ Чата: адрес проверяется каждые
                // 3 секунды, сессия сохраняется и импортируется сама.
                "startWbChatSession" -> {
                    // Скрипт приходит из Dart (тот же asset, что и в окне
                    // входа), поэтому путь к asset здесь не угадывается.
                    val host = findViewById<ViewGroup>(android.R.id.content)
                    val script = call.arguments as? String
                    if (host == null) {
                        result.error("wb_chat_host", "no view root", null)
                    } else if (script.isNullOrBlank()) {
                        result.error("wb_chat_script", null, null)
                    } else {
                        runOnUiThread { startWbChat(script, host) }
                        result.success(true)
                    }
                }
                "stopWbChatSession" -> {
                    wbChatBridge?.stop()
                    result.success(true)
                }
                "wbChatSession" -> result.success(wbChatBridge?.readSession())
                "openMaxBinding" -> openMaxBinding(result)
                // Скрытый WebView с MAX: держит страницу открытой, пока идёт
                // туннель, и пишет max-turn.json для ядра ToTS.
                "startMaxTurn" -> {
                    // WebView живёт в корне активности, но с нулевым размером:
                    // страница MAX открыта и невидима.
                    val host = findViewById<ViewGroup>(android.R.id.content)
                    if (host == null) {
                        result.error("max_turn_host", "no view root", null)
                    } else {
                        runOnUiThread { maxTurnBridge.start(host) }
                        result.success(true)
                    }
                }
                "stopMaxTurn" -> {
                    maxTurnBridge.stop()
                    result.success(true)
                }
                "installUpdate" -> {
                    try {
                        val root = java.io.File(cacheDir, "lalune-updates").canonicalFile
                        val apk = java.io.File(call.argument<String>("path").orEmpty()).canonicalFile
                        require(apk.parentFile?.parentFile == root && apk.name == "LaLune-Android.apk" && apk.isFile)
                        verifyUpdateApk(apk)
                        if (android.os.Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                            pendingUpdate = apk
                            startActivityForResult(
                                Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    android.net.Uri.parse("package:$packageName")),
                                UPDATE_PERMISSION_REQUEST
                            )
                        } else {
                            launchUpdateInstaller(apk)
                        }
                        result.success(null)
                    } catch (error: Exception) {
                        pendingUpdate = null
                        result.error("install_failed", "Не удалось открыть установщик Android", null)
                    }
                }
                "openUrl" -> {
                    // Только https-ссылки; открывает браузер/Telegram.
                    val url = call.argument<String>("url").orEmpty()
                    if (!url.startsWith("https://")) {
                        result.error("bad_url", "only https urls are allowed", null)
                    } else try {
                        startActivity(
                            Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("open_failed", e.javaClass.simpleName, null)
                    }
                }
                "requestVpnPermission" -> {
                    requestVpnPermission()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private var maxBindingDialog: Dialog? = null

    private val maxTurnBridge by lazy { MaxTurnBridge(this) }

    /// MAX-привязка: пользователь входит в свой аккаунт в WebView и открывает
    /// группу, которая будет использоваться для звонка. Возвращаем только
    /// адрес и ID группы; вход остаётся в WebView.
    @SuppressLint("SetJavaScriptEnabled")
    private fun openMaxBinding(result: MethodChannel.Result) {
        if (maxBindingDialog != null) {
            result.error("max_binding_busy", null, null)
            return
        }
        val dialog = Dialog(this, android.R.style.Theme_Material_NoActionBar)
        val ui = dialog.context
        fun dp(value: Int): Int = (value * ui.resources.displayMetrics.density + 0.5f).toInt()
        val webView = try {
            WebView(ui)
        } catch (_: RuntimeException) {
            result.error("max_binding_webview", null, null)
            return
        }
        webView.isFocusable = true
        webView.isFocusableInTouchMode = true
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            useWideViewPort = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
        }
        val toolbar = LinearLayout(ui).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.rgb(21, 26, 34))
            setPaddingRelative(dp(16), dp(4), dp(8), dp(4))
            addView(TextView(ui).apply {
                text = "Войдите в MAX и откройте нужную группу"
                textSize = 16f
                setTextColor(Color.WHITE)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) isAccessibilityHeading = true
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(Button(ui, null, android.R.attr.borderlessButtonStyle).apply {
                text = "Закрыть"
                setTextColor(Color.WHITE)
                setOnClickListener { dialog.dismiss() }
            })
        }
        dialog.setContentView(LinearLayout(ui).apply {
            orientation = LinearLayout.VERTICAL
            addView(toolbar, LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ))
            // Use all space below the toolbar, including after the keyboard appears.
            addView(webView, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        })
        dialog.window?.apply {
            clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE or
                WindowManager.LayoutParams.SOFT_INPUT_STATE_UNCHANGED)
        }
        val groupUrl = Regex("https://web\\.max\\.ru/-[0-9]+")
        var selected: String? = null
        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.url.scheme != "https"

            private fun checkGroup(view: WebView, url: String) {
                if (selected != null || !dialog.isShowing) return
                val clean = url.trimEnd('/')
                if (!groupUrl.matches(clean)) return
                // После выбора группы проверяем только признак входа.
                view.evaluateJavascript(maxSessionProbe) { raw ->
                    val binding = maxBindingJson(raw, clean)
                    if (binding != null && selected == null && dialog.isShowing) {
                        selected = binding
                        dialog.dismiss()
                    }
                }
            }

            override fun doUpdateVisitedHistory(view: WebView, url: String, isRebuild: Boolean) =
                checkGroup(view, url)

            override fun onPageFinished(view: WebView, url: String) = checkGroup(view, url)
        }
        dialog.setOnDismissListener {
            android.webkit.CookieManager.getInstance().flush()
            webView.stopLoading()
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.destroy()
            maxBindingDialog = null
            result.success(selected)
        }
        maxBindingDialog = dialog
        dialog.show()
        dialog.window?.setLayout(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        )
        webView.requestFocus()
        webView.loadUrl("https://web.max.ru/")
    }

    /// Собирает привязку из ответа WebView. Возвращает null, пока MAX не
    /// сохранил сессию аккаунта (то есть пока вход не выполнен).
    ///
    /// Возвращается только группа: сессия MAX остаётся в этом же WebView, и
    /// ядро получает TURN через него, а не через токен.
    private fun maxBindingJson(raw: String?, groupUrl: String): String? {
        val decoded = try {
            JSONObject(unescapeJavascript(raw.orEmpty()))
        } catch (_: Exception) {
            return null
        }
        if (!decoded.optBoolean("loggedIn")) return null
        return JSONObject()
            .put("group_url", groupUrl)
            .put("group_id", groupUrl.removePrefix("https://web.max.ru/"))
            .toString()
    }

    /// evaluateJavascript отдаёт JSON-строку внутри строки: снимаем кавычки и
    /// раскрываем экранирование.
    private fun unescapeJavascript(raw: String): String {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("\"")) return trimmed
        return try {
            JSONObject("{\"v\":$trimmed}").getString("v")
        } catch (_: Exception) {
            trimmed
        }
    }


/// Сообщает, сохранён ли вход в MAX. Значение токена не читается: страница
/// остаётся авторизованной сама и отдаёт TURN через свой сокет.
private val maxSessionProbe = """
    (() => {
        let auth = null;
        try { auth = JSON.parse(localStorage.getItem('__oneme_auth') || 'null'); } catch (e) { auth = null; }
        const token = auth && typeof auth.token === 'string' ? auth.token : '';
        return JSON.stringify({ loggedIn: token.length > 0 });
    })()
""".trimIndent()

    private var wbChatBridge: WbChatSessionBridge? = null

    /// Окно входа в ВБ Чат. Сессия берётся из самой страницы: токен не
    /// вводится и не передаётся, скрипт отдаёт то, что видит браузер.
    private fun openWbChat(script: String?, result: MethodChannel.Result) {
        if (script.isNullOrBlank()) {
            result.error("wb_chat_script", null, null)
            return
        }
        if (wbChatBridge?.isShowing == true) {
            result.error("wb_chat_busy", "Окно ВБ Чата уже открыто", null)
            return
        }
        if (!WbChatSessionBridge.isSupported()) {
            // Dart показывает по этому коду подсказку обновить WebView.
            result.error("wb_chat_webview_outdated", null, null)
            return
        }
        val bridge = wbChatBridge
            ?: WbChatSessionBridge(this, script) { account ->
                // Сессия сохранена сама: сообщаем UI, чтобы он обновил
                // состояние и импортировал её без действий пользователя.
                methodChannel?.invokeMethod("wbSessionSaved", account)
            }.also { wbChatBridge = it }
        bridge.show(this) { session -> result.success(session) }
    }

    /// Скрытая страница ВБ Чата на всё время работы приложения: она держит
    /// вход и каждые 3 секунды проверяет адрес, чтобы сохранить сессию.
    private fun startWbChat(script: String, host: ViewGroup) {
        val bridge = wbChatBridge
            ?: WbChatSessionBridge(this, script) { account ->
                methodChannel?.invokeMethod("wbSessionSaved", account)
            }.also { wbChatBridge = it }
        bridge.start(host)
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = ContextCompat.checkSelfPermission(
            this, Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQ_NOTIFICATIONS
            )
        }
    }

    private fun requestVpnPermission() {
        val intent = VpnService.prepare(this)
        if (intent != null) {
            startActivityForResult(intent, REQ_VPN)
        } else {
            Log.i(TAG, "VPN permission already granted")
        }
    }

    private val UPDATE_PERMISSION_REQUEST = 7106
    private var pendingUpdate: java.io.File? = null

    @Suppress("DEPRECATION")
    private fun verifyUpdateApk(apk: java.io.File) {
        val modern = android.os.Build.VERSION.SDK_INT >= 28
        val flags = if (modern) android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
            else android.content.pm.PackageManager.GET_SIGNATURES
        val archive = requireNotNull(packageManager.getPackageArchiveInfo(apk.path, flags))
        val installed = packageManager.getPackageInfo(packageName, flags)
        require(archive.packageName == installed.packageName)
        if (modern) {
            require(archive.longVersionCode >= installed.longVersionCode)
            val current = installed.signingInfo?.apkContentsSigners?.toSet().orEmpty()
            require(current.isNotEmpty() && archive.signingInfo?.apkContentsSigners?.toSet() == current)
        } else {
            require(archive.versionCode >= installed.versionCode)
            val current = installed.signatures?.toSet().orEmpty()
            require(current.isNotEmpty() && archive.signatures?.toSet() == current)
        }
    }

    private fun launchUpdateInstaller(apk: java.io.File) {
        val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.updates", apk)
        startActivity(Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == UPDATE_PERMISSION_REQUEST) {
            val apk = pendingUpdate
            pendingUpdate = null
            if (apk != null && android.os.Build.VERSION.SDK_INT >= 26 && packageManager.canRequestPackageInstalls()) {
                try {
                    verifyUpdateApk(apk)
                    launchUpdateInstaller(apk)
                } catch (_: Exception) {
                    android.widget.Toast.makeText(this, "Не удалось открыть установщик Android", android.widget.Toast.LENGTH_LONG).show()
                }
            }
            return
        }
        if (requestCode == REQ_VPN) {
            if (resultCode == RESULT_OK) {
                sharedBackend?.onVpnPermissionGranted()
            } else {
                sharedBackend?.onVpnPermissionDenied()
            }
        }
    }

    private fun startApiWatchdog() {
        watchdogJob?.cancel()
        watchdogJob = scope.launch {
            // Первый запуск сразу, дальше — по таймеру.
            ensureBackend("startup")
            while (isActive) {
                delay(WATCHDOG_INTERVAL_MS)
                ensureBackend("watchdog")
            }
        }
    }

    /**
     * Единственная точка запуска/перезапуска backend.
     * Идемпотентна и single-flight: если другой вызов уже работает — выходим.
     */
    private suspend fun ensureBackend(reason: String) {
        ensureBackendImpl(applicationContext, this, reason)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        soarChannel?.setMethodCallHandler(null)
        soarChannel = null
        closeSoarImports()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        maxTurnBridge.stop()
        maxBindingDialog?.dismiss()
        wbChatBridge?.stop()
        wbChatBridge = null
        watchdogJob?.cancel()
        watchdogJob = null
        scope.cancel()
        methodChannel?.setMethodCallHandler(null)
        super.onDestroy()
    }
}
