// SPDX-License-Identifier: Apache-2.0

package com.lalune.lalune

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.io.File
import java.util.UUID

/**
 * Окно и постоянная страница ВБ Чата.
 *
 * Сессия ВБ Чата не вводится и не передаётся токеном: скрипт
 * `auth/wb_chat_session.js` работает внутри самой страницы и отдаёт сессию,
 * которую видит браузер. Приложение сохраняет её в `session.wb-session` и
 * сразу отдаёт ядру ToTS.
 *
 * Требование по поведению: адрес проверяется каждые 3 секунды, и как только
 * открыта страница `https://chat.wb.ru/profile/privacySettings`, сессия
 * сохраняется автоматически — без ручного импорта.
 *
 * Окно входа и «невидимая» страница — это один и тот же WebView: после закрытия
 * диалога он остаётся живым (1×1, alpha 0) и продолжает опрашивать адрес, так
 * что повторный вход и повторное сохранение работают без открытия окна.
 */
@SuppressLint("SetJavaScriptEnabled")
class WbChatSessionBridge(
    private val context: Context,
    private val script: String,
    private val onSaved: (String) -> Unit,
) {
    companion object {
        private const val TAG = "LaLuneWbChat"
        private const val ORIGIN = "https://chat.wb.ru"
        private const val PRIVACY_PATH = "/profile/privacySettings"
        private const val POLL_MS = 3_000L
        private const val MAX_SESSION = 32 * 1024
        private const val SESSION_FILE = "la-lune/session.wb-session"

        /// Скрипт и приём сообщений требуют WebView с поддержкой
        /// DOCUMENT_START_SCRIPT и WEB_MESSAGE_LISTENER.
        fun isSupported(): Boolean =
            WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT) &&
                WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)
    }

    private val handler = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var popup: WebView? = null
    private var dialog: Dialog? = null
    private var host: ViewGroup? = null
    private var running = false
    private var savedAccount: String? = null
    private var titleView: TextView? = null
    private var frame: FrameLayout? = null
    private var result: ((String?) -> Unit)? = null

    val isShowing: Boolean get() = dialog?.isShowing == true

    private val sessionFile: File
        get() = File(context.filesDir, SESSION_FILE)

    /** Открывает окно входа. Возвращает сохранённую сессию или null. */
    fun show(activity: android.app.Activity, result: (String?) -> Unit) {
        if (dialog != null) {
            result(null)
            return
        }
        if (!isSupported()) {
            result(null)
            return
        }
        this.result = result
        // Страница после закрытия окна остаётся в корне активности: она
        // продолжает проверять адрес и сохраняет сессию без повторного входа.
        this.host = activity.findViewById(android.R.id.content)
        val dialog = Dialog(activity, android.R.style.Theme_Material_NoActionBar)
        this.dialog = dialog
        val ui = dialog.context
        fun dp(value: Int): Int = (value * ui.resources.displayMetrics.density + 0.5f).toInt()

        val title = TextView(ui).apply {
            text = "Вход в ВБ Чат"
            textSize = 18f
            setTextColor(Color.WHITE)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
        }
        titleView = title
        val toolbar = LinearLayout(ui).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.rgb(21, 26, 34))
            setPaddingRelative(dp(16), dp(4), dp(8), dp(4))
            addView(title, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(Button(ui, null, android.R.attr.borderlessButtonStyle).apply {
                text = "Закрыть"
                setTextColor(Color.WHITE)
                setOnClickListener { dialog.dismiss() }
            })
        }
        val frame = FrameLayout(ui).apply {
            descendantFocusability = ViewGroup.FOCUS_AFTER_DESCENDANTS
        }
        this.frame = frame
        val content = LinearLayout(ui).apply {
            orientation = LinearLayout.VERTICAL
            addView(
                toolbar,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            addView(frame, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        }
        // Full-screen dialogs can draw under system bars on recent Android.
        // Leave the toolbar and WebView inside the visible area, including with
        // the IME open.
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
            clearFlags(
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM,
            )
            setSoftInputMode(
                WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE or
                    WindowManager.LayoutParams.SOFT_INPUT_STATE_UNCHANGED,
            )
        }
        val browser = ensureWebView(context) ?: run {
            this.dialog = null
            this.result = null
            result(null)
            return
        }
        detach()
        frame.addView(
            browser,
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        )
        browser.visibility = android.view.View.VISIBLE
        browser.alpha = 1f
        browser.isFocusable = true
        browser.isFocusableInTouchMode = true
        dialog.setOnDismissListener {
            this.dialog = null
            park()
            val answer = savedAccount?.let { readSession() }
            val callback = this.result
            this.result = null
            callback?.invoke(answer)
        }
        dialog.show()
        dialog.window?.setLayout(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        )
        ViewCompat.requestApplyInsets(content)
        browser.requestFocus()
        if (browser.url.isNullOrEmpty()) {
            browser.loadUrl("$ORIGIN/")
        }
        startPolling()
    }

    /**
     * Запускает страницу ВБ Чата без окна: если пользователь уже входил,
     * сессия подхватится автоматически, как только откроется страница
     * настроек конфиденциальности.
     */
    fun start(host: ViewGroup) {
        if (!isSupported()) return
        this.host = host
        val browser = ensureWebView(context) ?: return
        if (dialog == null) {
            // После входа страница уже открыта: не перезагружаем её, иначе
            // потеряется текущий адрес (в том числе страница настроек).
            park()
            if (browser.url.isNullOrEmpty()) browser.loadUrl("$ORIGIN/")
        }
        startPolling()
    }

    fun stop() {
        running = false
        handler.removeCallbacksAndMessages(null)
        dialog?.dismiss()
        dialog = null
        popup?.let(::destroy)
        popup = null
        webView?.let(::destroy)
        webView = null
        frame = null
        titleView = null
        host = null
        result = null
    }

    /** Последняя сохранённая сессия (для UI после перезапуска). */
    fun readSession(): String? = try {
        val file = sessionFile
        if (!file.isFile || file.length() > MAX_SESSION) null else file.readText()
    } catch (_: Exception) {
        null
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun ensureWebView(ui: Context): WebView? {
        webView?.let { return it }
        val browser = try {
            WebView(ui)
        } catch (_: RuntimeException) {
            return null
        }
        browser.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            useWideViewPort = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setSupportMultipleWindows(true)
            javaScriptCanOpenWindowsAutomatically = true
        }
        browser.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView,
                request: WebResourceRequest,
            ): Boolean = request.url.scheme != "https"

            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                if (view === webView) titleView?.text = Uri.parse(url).host ?: "Вход в ВБ Чат"
                checkAddress(url)
            }

            override fun onPageFinished(view: WebView, url: String) {
                checkAddress(url)
            }
        }
        browser.webChromeClient = object : WebChromeClient() {
            override fun onCreateWindow(
                view: WebView,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: android.os.Message,
            ): Boolean {
                // Вход WBID открывается во всплывающем окне: без него страница
                // остаётся на экране авторизации.
                if (!isUserGesture || popup != null || !view.url.orEmpty().startsWith("$ORIGIN/")) {
                    return false
                }
                val transport = resultMsg.obj as? WebView.WebViewTransport ?: return false
                val child = try {
                    WebView(view.context)
                } catch (_: RuntimeException) {
                    return false
                }
                child.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    allowFileAccess = false
                    allowContentAccess = false
                }
                child.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        v: WebView,
                        request: WebResourceRequest,
                    ): Boolean = request.url.scheme != "https"
                }
                child.webChromeClient = object : WebChromeClient() {
                    override fun onCloseWindow(window: WebView) {
                        if (popup !== window) return
                        popup = null
                        destroy(window)
                        webView?.requestFocus()
                    }
                }
                popup = child
                (frame ?: host)?.addView(
                    child,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                transport.webView = child
                resultMsg.sendToTarget()
                child.requestFocus()
                return true
            }
        }
        WebViewCompat.addWebMessageListener(browser, "laluneWbSession", setOf(ORIGIN)) {
            _, message, sourceOrigin, isMainFrame, _ ->
            if (!isMainFrame) return@addWebMessageListener
            if (sourceOrigin.scheme != "https" || sourceOrigin.host != "chat.wb.ru") return@addWebMessageListener
            if (sourceOrigin.port != -1 && sourceOrigin.port != 443) return@addWebMessageListener
            if (message.type != WebMessageCompat.TYPE_STRING) return@addWebMessageListener
            val data = message.data ?: return@addWebMessageListener
            // Страница присылает сессию только со страницы настроек; адрес
            // проверяется ещё раз здесь, чтобы сохранение нельзя было
            // инициировать с другой страницы.
            val current = webView?.url.orEmpty()
            if (!isPrivacyPage(current)) return@addWebMessageListener
            save(data)
        }
        WebViewCompat.addDocumentStartJavaScript(browser, script, setOf(ORIGIN))
        webView = browser
        return browser
    }

    /** Прячет страницу в корень активности: она живёт, но не видна. */
    private fun park() {
        val browser = webView ?: return
        val root = host ?: return
        detach()
        browser.visibility = android.view.View.VISIBLE
        browser.alpha = 0f
        browser.isFocusable = false
        browser.isFocusableInTouchMode = false
        browser.layoutParams = ViewGroup.LayoutParams(1, 1)
        root.addView(browser)
    }

    private fun detach() {
        webView?.let { browser -> (browser.parent as? ViewGroup)?.removeView(browser) }
    }

    private fun destroy(view: WebView) {
        view.stopLoading()
        (view.parent as? ViewGroup)?.removeView(view)
        view.destroy()
    }

    private fun startPolling() {
        if (running) return
        running = true
        handler.postDelayed(::poll, POLL_MS)
    }

    private fun poll() {
        if (!running) return
        val browser = webView
        if (browser == null) {
            running = false
            return
        }
        browser.evaluateJavascript("location.href") { raw ->
            if (!running) return@evaluateJavascript
            val url = unquote(raw)
            if (url != null) checkAddress(url)
            handler.postDelayed(::poll, POLL_MS)
        }
    }

    /**
     * Требование: адрес проверяется каждые 3 секунды. Как только открыта
     * страница настроек конфиденциальности, сессия сохраняется сама.
     */
    private fun checkAddress(url: String) {
        if (!isPrivacyPage(url)) return
        val browser = webView ?: return
        // Сессию отдаёт сама страница: она уже знает и аккаунт, и токен.
        browser.evaluateJavascript(
            "(window.__laluneWbChat && window.__laluneWbChat.session()) || ''",
        ) { raw ->
            val session = unquote(raw)
            if (!session.isNullOrEmpty()) save(session)
        }
    }

    private fun isPrivacyPage(url: String): Boolean {
        return try {
            val parsed = Uri.parse(url.trim())
            if (parsed.scheme != "https" || parsed.host != "chat.wb.ru") return false
            parsed.path.orEmpty().trimEnd('/') == PRIVACY_PATH
        } catch (_: Exception) {
            false
        }
    }

    /** Пишет файл 0600 атомарно и сообщает приложению. */
    private fun save(raw: String) {
        if (raw.isEmpty() || raw.length > MAX_SESSION) return
        val account = try {
            val value = JSONObject(raw)
            if (value.optInt("version") != 1) return
            val id = value.optString("user_id").trim()
            val token = value.optString("access_token")
            if (id.isEmpty() || token.isEmpty()) return
            id
        } catch (_: Exception) {
            return
        }
        if (savedAccount == account && readSession() == raw) return
        try {
            val target = sessionFile
            target.parentFile?.mkdirs()
            val staging = File(target.parentFile, ".wb-session-${UUID.randomUUID()}")
            staging.writeText(raw)
            staging.setReadable(false, false)
            staging.setReadable(true, true)
            staging.setWritable(false, false)
            staging.setWritable(true, true)
            if (!staging.renameTo(target)) {
                target.writeText(raw)
                staging.delete()
            }
        } catch (error: Exception) {
            Log.w(TAG, "cannot store the WB Chat session: ${error.message}")
            return
        }
        savedAccount = account
        Log.i(TAG, "WB Chat session saved for account $account")
        onSaved(account)
        // Сессия сохранена автоматически — окно входа больше не нужно.
        dialog?.dismiss()
    }

    /** evaluateJavascript отдаёт JSON-строку внутри строки. */
    private fun unquote(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        if (trimmed.isEmpty() || trimmed == "null") return null
        return try {
            JSONObject("{\"v\":$trimmed}").getString("v")
        } catch (_: Exception) {
            trimmed.trim('"')
        }
    }
}
