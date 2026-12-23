package com.lalune.lalune

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/**
 * Скрытый WebView, который держит открытой страницу MAX и отдаёт TURN для
 * запущенного туннеля.
 *
 * MAX разрешает только один сокет приложения на устройство, поэтому ядро не
 * может открыть своё соединение. Вместо этого страница MAX остаётся живой в
 * невидимом WebView: шим подменяет `WebSocket` до старта приложения, а мы
 * просим у него токен звонка и параметры ICE через тот же сокет.
 *
 * Файл `max-turn.json` пишется в каталог данных LaLune; ядро читает его при
 * каждом bootstrap и не требует браузера на телефоне. Мост не зависит от
 * протокола: его используют и ToTS (`TOTS_MAX_TURN_FILE`), и MRTT
 * (`-personal-max -max-turn-file`).
 */
@SuppressLint("SetJavaScriptEnabled")
class MaxTurnBridge(private val context: Context) {
    companion object {
        private const val TAG = "LaLuneMaxTurn"
        private const val POLL_MS = 2_000L
        private const val TIMEOUT_MS = 5 * 60 * 1000L
        private const val GROUP_URL = "https://web.max.ru/-"
    }

    private val handler = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var running = false
    private var groupId: String? = null
    private var startedAt = 0L
    /** Последняя причина, о которой уже сказали в лог: не повторяем каждые 2 с. */
    private var lastReason: String? = null

    /** Пишет и в logcat, и в «Логи» приложения — иначе отказ моста не виден. */
    private fun note(message: String) {
        Log.i(TAG, message)
        Backend.note("[MAX] $message")
    }

    /** Говорит причину один раз, пока она не сменится. */
    private fun noteOnce(reason: String, message: String) {
        if (lastReason == reason) return
        lastReason = reason
        note(message)
    }

    private val outputFile: File
        get() = File(context.filesDir, "la-lune/max-turn.json")

    private val bindingFile: File
        get() = File(context.filesDir, "la-lune/max-binding.json")

    /** Группа из привязки, созданной экраном «Привязать». */
    private fun boundGroup(): String? = try {
        if (!bindingFile.isFile) null
        else JSONObject(bindingFile.readText()).optString("group_id").trim()
            .takeIf { it.matches(Regex("-[0-9]{1,19}")) }
    } catch (_: Exception) {
        null
    }

    /** Keeps the current page running when the VPN reports another status update. */
    fun start(host: ViewGroup) {
        try {
            startInternal(host)
        } catch (error: Exception) {
            failStart(error)
        } catch (error: LinkageError) {
            failStart(error)
        }
    }

    private fun failStart(error: Throwable) {
        noteOnce(
            "start:${error.javaClass.simpleName}",
            "не удалось открыть скрытый WebView MAX: ${error.message ?: error.javaClass.simpleName}",
        )
        stop()
    }

    /** A destroyed or old WebView must not turn a JS call into a main-thread crash. */
    private fun evaluate(browser: WebView, script: String, callback: (String?) -> Unit) {
        try {
            browser.evaluateJavascript(script, callback)
        } catch (error: Exception) {
            noteOnce(
                "eval:${error.javaClass.simpleName}",
                "WebView MAX не выполнил скрипт: ${error.message ?: error.javaClass.simpleName}",
            )
            stop()
        } catch (error: LinkageError) {
            noteOnce(
                "eval:${error.javaClass.simpleName}",
                "WebView MAX не выполнил скрипт: ${error.message ?: error.javaClass.simpleName}",
            )
            stop()
        }
    }

    private fun startInternal(host: ViewGroup) {
        val group = boundGroup()
        if (group == null) {
            noteOnce("unbound", "MAX не привязан: max-binding.json без группы — туннель пойдёт без TURN MAX")
            return
        }
        if (running && groupId == group) return
        stop()
        groupId = group
        startedAt = System.currentTimeMillis()
        running = true
        val browser = try {
            WebView(context)
        } catch (_: RuntimeException) {
            running = false
            return
        }
        browser.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            cacheMode = WebSettings.LOAD_DEFAULT
        }
        // Нулевой размер: страница живёт, но пользователь её не видит.
        browser.layoutParams = ViewGroup.LayoutParams(1, 1)
        browser.alpha = 0f
        browser.isFocusable = false
        // DOCUMENT_START_SCRIPT is reliable on modern WebView. Android 10 can
        // ship an older WebView where the feature check/registration is the
        // first thing that fails when the VPN starts; use the request
        // interception fallback there instead of risking the whole app.
        var injectAtDocumentStart = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            runCatching {
                WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
            }.getOrDefault(false)
        if (injectAtDocumentStart) {
            try {
                val shim = context.assets.open("max_shim.js").bufferedReader().use { it.readText() }
                WebViewCompat.addDocumentStartJavaScript(browser, shim, setOf("https://web.max.ru"))
            } catch (error: Exception) {
                injectAtDocumentStart = false
                noteOnce(
                    "document-start:${error.javaClass.simpleName}",
                    "не удалось подключить шим MAX через DOCUMENT_START_SCRIPT: ${error.message}",
                )
            }
        }
        if (!injectAtDocumentStart) {
            browser.webViewClient = object : WebViewClient() {
                override fun shouldInterceptRequest(
                    view: WebView,
                    request: WebResourceRequest,
                ): WebResourceResponse? {
                    if (!request.isForMainFrame || request.url.scheme != "https" ||
                        request.url.host != "web.max.ru") return null
                    return injectShim(request.url.toString())
                }
            }
        }
        webView = browser
        host.addView(browser)
        lastReason = null
        note("открываю страницу MAX для группы $group")
        browser.loadUrl("https://web.max.ru/$group")
        handler.postDelayed(::poll, POLL_MS)
    }

    fun stop() {
        running = false
        handler.removeCallbacksAndMessages(null)
        webView?.let { browser ->
            runCatching { (browser.parent as? ViewGroup)?.removeView(browser) }
            runCatching { browser.stopLoading() }
            runCatching { browser.destroy() }
        }
        webView = null
    }

    /** Загружает документ MAX и вставляет шим перед остальными скриптами. */
    private fun injectShim(url: String): WebResourceResponse? = try {
        val connection = URL(url).openConnection() as HttpURLConnection
        connection.connectTimeout = 15_000
        connection.readTimeout = 20_000
        connection.instanceFollowRedirects = true
        CookieManager.getInstance().getCookie(url)?.let {
            connection.setRequestProperty("Cookie", it)
        }
        connection.setRequestProperty("Accept", "text/html")
        val html = connection.inputStream.bufferedReader().use { it.readText() }
        val shim = context.assets.open("max_shim.js").bufferedReader().use { it.readText() }
        // ⚠️ Шим обязан стоять РАНЬШЕ бандла MAX: он подменяет WebSocket, и
        // если приложение успеет сохранить ссылку на родной конструктор,
        // window.__totsMax.ready() останется false навсегда. Вставка по
        // литералу "<head>" молча не срабатывала на любой странице, где тег
        // записан иначе ("<head lang=...>", "<head >", "<HEAD>") — мост при
        // этом «работал», файла не было, и в логе не оставалось ни строчки.
        val injected = injectIntoHead(html, shim)
        if (injected == null) {
            noteOnce("no-head", "в HTML MAX не нашлось места для шима — TURN получить нельзя")
        }
        connection.disconnect()
        WebResourceResponse(
            "text/html",
            "utf-8",
            200,
            "OK",
            mapOf("Cache-Control" to "no-store"),
            ByteArrayInputStream((injected ?: html).toByteArray()),
        )
    } catch (error: Exception) {
        noteOnce("fetch:${error.javaClass.simpleName}", "не удалось прочитать страницу MAX: ${error.message}")
        null
    }

    /**
     * Вставляет шим в <head>, как бы тег ни был записан. Возвращает null,
     * если места не нашлось: тогда страница отдаётся как есть, а причина
     * уходит в лог — молчаливый отказ здесь стоил дороже всего.
     */
    private fun injectIntoHead(html: String, shim: String): String? {
        val script = "<script>$shim</script>"
        val head = Regex("<head(\\s[^>]*)?>", RegexOption.IGNORE_CASE).find(html)
        if (head != null) {
            return html.substring(0, head.range.last + 1) + script +
                html.substring(head.range.last + 1)
        }
        // Документ без <head> — не повод сдаться: браузер сам создаст head,
        // если скрипт стоит в начале документа.
        if (html.contains("<html", ignoreCase = true)) {
            return Regex("<html(\\s[^>]*)?>", RegexOption.IGNORE_CASE).find(html)?.let { tag ->
                html.substring(0, tag.range.last + 1) + script +
                    html.substring(tag.range.last + 1)
            }
        }
        return null
    }

    private fun poll() {
        if (!running) return
        if (System.currentTimeMillis() - startedAt > TIMEOUT_MS) {
            noteOnce("timeout", "MAX не отдал TURN за 5 минут — остаётся прошлое назначение")
            return
        }
        val browser = webView ?: return
        // Метки явные: три вложенных evaluateJavascript с одинаковым именем
        // дают неоднозначный return@evaluateJavascript, и компилятор ругается
        // на «more than one label with such a name».
        evaluate(browser, "location.href") href@{ url ->
            if (!running) return@href
            val current = url?.trim('"')?.trimEnd('/').orEmpty()
            if (!current.startsWith(GROUP_URL)) {
                // Самый частый случай: MAX увёл на вход или на другой экран.
                // Без этой строки пользователь видел только «файл не создан».
                noteOnce(
                    "url:$current",
                    "страница MAX не на группе ($current) — вероятно, нужен повторный вход в MAX",
                )
                handler.postDelayed(::poll, POLL_MS)
                return@href
            }
            awaitShim(browser, current)
        }
    }

    /** Ждёт, пока шим выполнится и сокет MAX откроется, затем забирает TURN. */
    private fun awaitShim(browser: WebView, pageUrl: String) {
        // Один вызов спрашивает оба факта: шим вообще есть и сокет открыт.
        evaluate(
            browser,
            "JSON.stringify({shim: !!window.__totsMax, ready: !!(window.__totsMax && window.__totsMax.ready())})",
        ) state@{ raw ->
            if (!running) return@state
            val facts = unquote(raw).orEmpty()
            if (!facts.contains("\"shim\":true")) {
                noteOnce("no-shim", "шим не выполнился на странице MAX — TURN получить нельзя")
                handler.postDelayed(::poll, POLL_MS)
                return@state
            }
            if (!facts.contains("\"ready\":true")) {
                noteOnce("socket", "шим на месте, сокет MAX ещё не открыт — жду")
                handler.postDelayed(::poll, POLL_MS)
                return@state
            }
            takeTurn(browser, pageUrl)
        }
    }

    /** Просит у страницы TURN и сохраняет его для ядра. */
    private fun takeTurn(browser: WebView, pageUrl: String) {
        val script = """
            (() => {
              if (!window.__laluneTurnAttempt) {
                const attempt = { done: false, result: null };
                window.__laluneTurnAttempt = attempt;
                ${turnScript(pageUrl.removePrefix(GROUP_URL))}
                  .then(result => { attempt.result = result; })
                  .catch(() => { attempt.result = JSON.stringify({ ok: false, stage: 'script' }); })
                  .finally(() => { attempt.done = true; });
              }
              const attempt = window.__laluneTurnAttempt;
              if (!attempt.done) return null;
              delete window.__laluneTurnAttempt;
              return attempt.result;
            })()
        """.trimIndent()
        evaluate(browser, script) value@{ raw ->
            if (!running || webView !== browser) return@value
            if (writeAssignment(unquote(raw), pageUrl)) {
                lastReason = null
                note("TURN MAX получен и записан в max-turn.json")
            } else {
                handler.postDelayed(::poll, POLL_MS)
            }
        }
    }

    /** Сохраняет назначение TURN для ядра. */
    private fun writeAssignment(raw: String?, groupUrl: String): Boolean {
        if (raw.isNullOrBlank()) return false
        return try {
            val value = JSONObject(raw)
            if (!value.optBoolean("ok")) {
                val stage = value.optString("stage")
                noteOnce("turn:$stage", "MAX не выдал TURN на этапе $stage")
                return false
            }
            val candidates = value.optJSONArray("assignments") ?: return false
            val grants = linkedMapOf<Pair<String, String>, JSONObject>()
            for (index in 0 until candidates.length()) {
                val entry = candidates.optJSONObject(index) ?: continue
                val username = entry.optString("username")
                val password = entry.optString("password")
                val urls = entry.optJSONArray("urls") ?: continue
                val stamp = username.substringBefore(':').toLongOrNull() ?: 0L
                if (username.isEmpty() || password.isEmpty() || urls.length() == 0 ||
                    stamp <= System.currentTimeMillis() / 1000) continue
                val grant = grants.getOrPut(username to password) {
                    entry.put("expires_at", stamp)
                }
                val existing = grant.getJSONArray("urls")
                val combined = (0 until existing.length()).map(existing::getString) +
                    (0 until urls.length()).map(urls::getString)
                grant.put("urls", org.json.JSONArray(combined.distinct()))
            }
            if (grants.isEmpty()) return false
            // Keep the first grant at the root for MRTT and older cores.
            val out = JSONObject(grants.values.first().toString())
                .put("group_id", "-${groupUrl.removePrefix(GROUP_URL)}")
                .put("assignments", org.json.JSONArray(grants.values.toList()))
            note("Наборов TURN ${grants.size}, реле ${grants.values.sumOf { it.getJSONArray("urls").length() }}")
            val target = outputFile
            target.parentFile?.mkdirs()
            val staging = File(target.parentFile, ".max-turn.${System.nanoTime()}.json")
            staging.writeText(out.toString())
            if (!staging.renameTo(target)) {
                target.writeText(out.toString())
                staging.delete()
            }
            true
        } catch (error: Exception) {
            Log.w(TAG, "cannot store the MAX assignment: ${error.message}")
            false
        }
    }

    /** evaluateJavascript отдаёт JSON-строку внутри строки. */
    private fun unquote(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        if (trimmed.isEmpty() || trimmed == "null") return null
        return try {
            JSONObject("{\"v\":$trimmed}").getString("v")
        } catch (_: Exception) {
            trimmed
        }
    }

    private fun turnScript(group: String): String = """
        (async () => {
          const group = "-$group";
          const apiKey = 'CNHIJPLGDIHBABABA';
          const fail = stage => ({ ok: false, stage });
          const assignment = async existingId => {
          for (let i = 0; i < 40 && !window.__totsMax.ready(); i++) {
            await new Promise(done => setTimeout(done, 500));
          }
          if (!window.__totsMax.ready()) return fail('socket');
          let callToken;
          try {
            const answer = await window.__totsMax.request(158, {});
            callToken = answer && answer.payload && answer.payload.token;
          } catch (e) { return fail('call-token'); }
          if (!callToken) return fail('call-token');
          const form = fields => new URLSearchParams(Object.assign({
            format: 'JSON', application_key: apiKey,
          }, fields)).toString();
          const post = async fields => {
            const response = await fetch('https://calls.okcdn.ru/fb.do', {
              method: 'POST',
              headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
              body: form(fields),
            });
            return response.json();
          };
          let login;
          try {
            login = await post({
              method: 'auth.anonymLogin',
              session_data: JSON.stringify({
                auth_token: callToken, client_type: 'SDK_JS', client_version: '1.1',
                device_id: crypto.randomUUID(), version: 3,
              }),
            });
          } catch (e) { return fail('calls-login'); }
          const sessionKey = login && login.session_key;
          if (!sessionKey) return fail('calls-login');
          let id = existingId;
          if (!id) {
            const conversationId = crypto.randomUUID();
            let started;
            try {
              started = await post({
                method: 'vchat.startConversation',
                conversationId, isVideo: 'false', protocolVersion: '5', session_key: sessionKey,
                payload: JSON.stringify({ is_video: false, chat_id: group }),
              });
            } catch (e) { return fail('call'); }
            id = conversationId;
            if (started && typeof started.id === 'string' && started.id.length === 36) id = started.id;
            else if (started && typeof started.conversationId === 'string' && started.conversationId.length === 36) id = started.conversationId;
          }
          try {
            await post({
              method: 'vchat.joinConversation', conversationId: id, isVideo: 'false',
              session_key: sessionKey, payload: JSON.stringify({ is_video: false }),
            });
          } catch (e) { }
          let ice;
          try {
            ice = await post({ method: 'vchat.getConversationParams', conversationId: id, session_key: sessionKey });
          } catch (e) { return fail('params'); }
          const turn = ice && (ice.turn_server || (ice.turn_servers || [])[0] || null);
          const stun = ice && (ice.stun_server || (ice.stun_servers || [])[0] || null);
          if (!turn) return fail('turn');
          const urls = Array.isArray(turn.urls) ? turn.urls : (typeof turn.urls === 'string' ? turn.urls.split(',') : []);
          return {
            ok: true,
            conversation_id: id,
            username: turn.username || turn.user || '',
            password: turn.credential || turn.password || '',
            urls: urls.map(url => String(url).trim()).filter(url => url.indexOf('turn:') === 0),
            stun: stun ? (Array.isArray(stun.urls) ? stun.urls : [stun.urls]).filter(url => String(url).indexOf('stun:') === 0) : [],
          };
          };
          const first = await assignment(null);
          if (!first.ok) return JSON.stringify(first);
          const second = await assignment(first.conversation_id);
          return JSON.stringify({
            ok: true,
            assignments: second.ok ? [first, second] : [first],
          });
        })()
    """.trimIndent()
}
