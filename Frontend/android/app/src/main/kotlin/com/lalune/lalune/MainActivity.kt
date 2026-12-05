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
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.Message
import android.os.SystemClock
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceResponse
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.webkit.WebMessageCompat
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
         * приложения, но Activity может отсутствовать. Возвращает true, если
         * backend отвечает на /ping.
         */
        suspend fun ensureBackendFromService(context: Context): Boolean {
            val app = context.applicationContext
            ensureBackendImpl(app, null, "tile")
            // HTTP-сервер поднимается в отдельном потоке и может ещё
            // освобождать порт после перезапуска: ждём готовности, а не
            // считаем первый же отказ окончательным.
            repeat(20) {
                if (isBackendAlive(app)) return true
                delay(250)
            }
            return false
        }

        /**
         * Проверка живости HTTP-сервера. Вынесена в companion: её используют и
         * Activity-watchdog, и плитка.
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
    private var wbChatDialog: Dialog? = null
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private var watchdogJob: Job? = null

    private val apiPort: Int get() = Backend.portFor(packageName)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.i(TAG, "onCreate pkg=$packageName apiPort=$apiPort")

        sharedBackend?.attachActivity(this)
        requestNotificationPermissionIfNeeded()
        startApiWatchdog()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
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

    @SuppressLint("SetJavaScriptEnabled")
    private fun openWbChat(script: String?, result: MethodChannel.Result) {
        if (wbChatDialog != null) {
            result.error("wb_chat_busy", "Окно ВБ Чата уже открыто", null)
            return
        }
        if (script.isNullOrBlank()) {
            result.error("wb_chat_script", null, null)
            return
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT) ||
            !WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            result.error("wb_chat_webview_outdated", null, null)
            return
        }

        val origin = "https://chat.wb.ru"
        val cookies = CookieManager.getInstance()
        var session: String? = null
        val title = "Вход в ВБ Чат"
        val dialog = Dialog(this, android.R.style.Theme_Material_NoActionBar)
        val ui = dialog.context
        fun dp(value: Int): Int = (value * ui.resources.displayMetrics.density + 0.5f).toInt()

        val titleView = TextView(ui).apply {
            text = title
            textSize = 18f
            setTextColor(Color.WHITE)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) isAccessibilityHeading = true
        }
        val toolbar = LinearLayout(ui).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.rgb(21, 26, 34))
            setPaddingRelative(dp(16), dp(4), dp(8), dp(4))
            addView(titleView, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(Button(ui, null, android.R.attr.borderlessButtonStyle).apply {
                text = "Закрыть"
                setTextColor(Color.WHITE)
                setOnClickListener { dialog.dismiss() }
            })
        }
        val frame = FrameLayout(ui).apply {
            descendantFocusability = ViewGroup.FOCUS_AFTER_DESCENDANTS
        }
        val content = LinearLayout(ui).apply {
            orientation = LinearLayout.VERTICAL
            addView(toolbar, LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ))
            // Give the WebView a measured area, including after the IME appears.
            addView(frame, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        }
        // Full-screen dialogs can draw under system bars on recent Android.
        // Leave the toolbar and WebView inside the visible area, including with the IME open.
        ViewCompat.setOnApplyWindowInsetsListener(content) { view, windowInsets ->
            val insets = windowInsets.getInsets(
                WindowInsetsCompat.Type.systemBars() or
                    WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime()
            )
            view.setPadding(insets.left, insets.top, insets.right, insets.bottom)
            WindowInsetsCompat.CONSUMED
        }
        dialog.setContentView(content)
        dialog.window?.apply {
            WindowCompat.setDecorFitsSystemWindows(this, false)
            clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE or
                WindowManager.LayoutParams.SOFT_INPUT_STATE_UNCHANGED)
        }

        val client = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.url.scheme != "https"

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                if (request.isForMainFrame) {
                    Log.w(TAG, "WB Chat main page load failed: WebView code ${error.errorCode}")
                }
            }

            override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
                if (request.isForMainFrame) {
                    Log.w(TAG, "WB Chat main page HTTP status ${response.statusCode}")
                }
            }

            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                if (frame.getChildAt(frame.childCount - 1) === view) {
                    titleView.text = Uri.parse(url).host ?: title
                }
            }
        }
        fun newWebView() = WebView(ui).apply {
            isFocusable = true
            isFocusableInTouchMode = true
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                useWideViewPort = true
                allowFileAccess = false
                allowContentAccess = false
                mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            }
            // The WB ID flow can use embedded cross-site authentication requests.
            // Enable their cookies only on the dedicated login views.
            cookies.setAcceptThirdPartyCookies(this, true)
            webViewClient = client
            WebViewCompat.addWebMessageListener(this, "laluneWbSession", setOf(origin)) {
                _, message, sourceOrigin, isMainFrame, _ ->
                if (isMainFrame && sourceOrigin.scheme == "https" && sourceOrigin.host == "chat.wb.ru" &&
                    (sourceOrigin.port == -1 || sourceOrigin.port == 443) &&
                    message.type == WebMessageCompat.TYPE_STRING && session == null && dialog.isShowing) {
                    val data = message.data
                    if (data != null && data.length <= 32768) {
                        session = data
                        dialog.dismiss()
                    }
                }
            }
            WebViewCompat.addDocumentStartJavaScript(this, script, setOf(origin))
        }
        fun destroy(view: WebView) {
            view.stopLoading()
            frame.removeView(view)
            view.destroy()
        }

        val webView = try {
            newWebView()
        } catch (_: RuntimeException) {
            result.error("wb_chat_webview", "Не удалось запустить Android WebView", null)
            return
        }
        var popup: WebView? = null
        webView.settings.setSupportMultipleWindows(true)
        webView.webChromeClient = object : WebChromeClient() {
            override fun onCreateWindow(
                view: WebView, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message
            ): Boolean {
                if (!isUserGesture || popup != null || !view.url.orEmpty().startsWith("$origin/")) {
                    return false
                }
                val transport = resultMsg.obj as? WebView.WebViewTransport ?: return false
                val child = try {
                    newWebView()
                } catch (_: RuntimeException) {
                    return false
                }
                child.webChromeClient = object : WebChromeClient() {
                    override fun onCloseWindow(window: WebView) {
                        if (popup !== window) return
                        popup = null
                        cookies.flush()
                        destroy(window)
                        titleView.text = webView.url?.let { Uri.parse(it).host } ?: title
                        webView.requestFocus()
                    }
                }
                popup = child
                frame.addView(child, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                transport.webView = child
                resultMsg.sendToTarget()
                child.requestFocus()
                return true
            }
        }
        frame.addView(webView, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        dialog.setOnDismissListener {
            wbChatDialog = null
            cookies.flush()
            val child = popup
            popup = null
            child?.let(::destroy)
            destroy(webView)
            result.success(session)
        }
        wbChatDialog = dialog
        dialog.show()
        dialog.window?.setLayout(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT
        )
        ViewCompat.requestApplyInsets(content)
        webView.requestFocus()
        webView.loadUrl("$origin/")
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

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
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

    override fun onDestroy() {
        maxTurnBridge.stop()
        maxBindingDialog?.dismiss()
        wbChatDialog?.dismiss()
        watchdogJob?.cancel()
        watchdogJob = null
        scope.cancel()
        methodChannel?.setMethodCallHandler(null)
        super.onDestroy()
    }
}
