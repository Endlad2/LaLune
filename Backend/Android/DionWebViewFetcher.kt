// SPDX-License-Identifier: Apache-2.0
//
// Нативный WebView для OAuth-авторизации Dion.

package com.lalune.lalune

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.view.KeyEvent
import android.view.ViewGroup
import android.view.Window
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.ProgressBar
import org.json.JSONObject
import java.io.File
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLDecoder
import java.util.concurrent.atomic.AtomicBoolean

class DionWebViewFetcher(
    private val activity: Activity,
    private val context: Context,
    private val peer: String = "",
    private val onSuccess: (DionAuthResult) -> Unit,
    private val onError: (String) -> Unit,
) {
    companion object {
        private const val TAG = "LaLune-DionWebView"
        private const val CLIENT_ID = "tots"
        private const val REDIRECT_URI = "lalune://dion-callback"
        private const val SCOPE = "openid profile email turn"
        private val DION_AUTH_URL = "https://dion.ru/auth?client_id=$CLIENT_ID&redirect_uri=" + Uri.encode(REDIRECT_URI) + "&scope=$SCOPE&response_type=code&state=lalune_tots"
        private const val DION_TOKEN_URL = "https://api.dion.ru/oauth/token"
        private const val DION_TURN_URL = "https://api.dion.ru/v1/turn/allocate"
        private const val TIMEOUT_MS = 5 * 60 * 1000L
    }

    private var dialog: Dialog? = null
    private var webView: WebView? = null
    private val handler = Handler(Looper.getMainLooper())
    private val finished = AtomicBoolean(false)
    private var deadlineMs = 0L

    fun start() {
        if (activity.isFinishing || (Build.VERSION.SDK_INT >= Build.VERSION_CODES.JELLY_BEAN_MR1 && activity.isDestroyed)) {
            onError("Activity недоступна"); return
        }
        deadlineMs = System.currentTimeMillis() + TIMEOUT_MS
        showDialogAndLoad()
    }

    fun cancel() {
        if (!finished.compareAndSet(false, true)) return
        cleanup(); onError("cancelled")
    }

    private fun showDialogAndLoad() {
        Log.d(TAG, "showDialogAndLoad")
        val d = Dialog(activity)
        d.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val window = d.window
        window?.setBackgroundDrawable(ColorDrawable(Color.WHITE))
        d.setCancelable(true); d.setCanceledOnTouchOutside(false)
        d.setOnKeyListener { _, keyCode, event ->
            if (keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                if (!finished.get()) finishWithError("окно закрыто пользователем"); true
            } else false
        }
        val wv = buildWebView()
        val container = FrameLayout(activity)
        container.layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        val progressBar = ProgressBar(activity, null, android.R.attr.progressBarStyleLarge)
        progressBar.layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        progressBar.isIndeterminate = true
        val progressContainer = FrameLayout(activity)
        progressContainer.layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        progressContainer.addView(progressBar, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, android.view.Gravity.CENTER))
        container.addView(wv); container.addView(progressContainer)
        d.setContentView(container)
        window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        try { d.show() } catch (e: Exception) { finishWithError("не удалось открыть окно: ${e.message}"); return }
        window?.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        dialog = d; webView = wv
        wv.loadUrl(DION_AUTH_URL)
        Log.d(TAG, "Loading Dion auth URL: $DION_AUTH_URL")
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildWebView(): WebView {
        val wv = WebView(activity).apply {
            settings.javaScriptEnabled = true; settings.domStorageEnabled = true; settings.databaseEnabled = true
            settings.mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            settings.setSupportMultipleWindows(true); settings.javaScriptCanOpenWindowsAutomatically = true
        }
        CookieManager.getInstance().removeAllCookies(null)
        wv.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val url = request.url.toString(); Log.d(TAG, "Navigation: $url")
                if (url.startsWith(REDIRECT_URI)) { handleRedirect(url, peer); return true }
                return false
            }
            override fun onPageStarted(view: WebView?, url: String?, favicon: Bitmap?) { super.onPageStarted(view, url, favicon); Log.d(TAG, "Page started: $url") }
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url); Log.d(TAG, "Page finished: $url")
                (dialog?.findViewById<ProgressBar>(android.R.id.progress) ?: return).visibility = android.view.View.GONE
            }
            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: android.webkit.WebResourceError) {
                super.onReceivedError(view, request, error); Log.e(TAG, "WebView error: ${error.description}")
            }
        }
        return wv
    }

    private fun handleRedirect(url: String, peer: String) {
        Log.d(TAG, "Handling redirect: $url")
        val uri = Uri.parse(url)
        val code = uri.getQueryParameter("code")
        val error = uri.getQueryParameter("error")
        val errorDescription = uri.getQueryParameter("error_description")
        if (error != null) { finishWithError("Ошибка авторизации: $error - ${errorDescription ?: ""}"); return }
        if (code == null || code.isEmpty()) { finishWithError("Не получен код авторизации"); return }
        exchangeCodeForToken(code, peer)
    }

    private fun allocateTurn(result: DionAuthResult, peer: String): JSONObject {
        val connection = (URL(DION_TURN_URL).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"; doOutput = true; connectTimeout = 10000; readTimeout = 30000
            setRequestProperty("Content-Type", "application/json"); setRequestProperty("Accept", "application/json")
            setRequestProperty("Authorization", "Bearer ${result.token}")
        }
        val payload = JSONObject().put("authorization_id", result.authorizationId).put("peer", peer)
        connection.outputStream.use { it.write(payload.toString().toByteArray()) }
        val code = connection.responseCode
        val stream = if (code in 200..299) connection.inputStream else connection.errorStream
        val body = stream?.bufferedReader()?.use { it.readText() } ?: ""
        if (code !in 200..299) {
            val message = runCatching { JSONObject(body).optString("error_description") }.getOrNull()
                ?: runCatching { JSONObject(body).optString("error") }.getOrNull()
                ?: "HTTP $code"
            throw IllegalStateException("Dion не выдал TURN: $message")
        }
        val json = JSONObject(body)
        val servers = json.optJSONArray("turn_servers")
            ?: throw IllegalStateException("Dion не выдал TURN-реле")
        val server = servers.optJSONObject(0)
            ?: throw IllegalStateException("Dion не выдал TURN-реле")
        val username = server.optString("username", "")
        val password = server.optString("password", "")
        if (username.isEmpty() || password.isEmpty()) {
            throw IllegalStateException("Dion: у TURN-реле нет логина или пароля")
        }
        val urls = org.json.JSONArray()
        val addresses = server.optJSONArray("addresses")
        if (addresses != null) {
            for (index in 0 until addresses.length()) {
                val address = addresses.optString(index, "").trim()
                if (address.isNotEmpty()) urls.put("turn:$address")
            }
        }
        val address = server.optString("address", "").trim()
        if (address.isNotEmpty()) urls.put("turn:$address")
        if (urls.length() == 0) throw IllegalStateException("Dion: TURN-ответ без адресов")
        val refreshAfter = json.optLong("refresh_after", 0)
        val expiresAt = if (refreshAfter > 0) refreshAfter else System.currentTimeMillis() / 1000 + 600
        val assignment = JSONObject().put("username", username).put("password", password).put("urls", urls).put("expires_at", expiresAt)
        return JSONObject().put("username", username).put("password", password).put("urls", urls).put("expires_at", expiresAt)
            .put("assignments", org.json.JSONArray().put(assignment))
    }

    private fun writeTurnFile(document: JSONObject) {
        val dir = File(context.filesDir, "la-lune").apply { mkdirs() }
        val target = File(dir, "dion-turn.json")
        val staging = File(dir, ".dion-turn.${System.nanoTime()}.json")
        staging.writeText(document.toString())
        if (!staging.renameTo(target)) {
            target.writeText(document.toString())
            staging.delete()
        }
    }

    private fun exchangeCodeForToken(code: String, peer: String) {
        Log.d(TAG, "Exchanging code for token...")
        Thread {
            try {
                val url = URL(DION_TOKEN_URL)
                val conn = url.openConnection() as HttpURLConnection
                conn.requestMethod = "POST"; conn.doOutput = true; conn.connectTimeout = 10000; conn.readTimeout = 10000
                conn.setRequestProperty("Content-Type", "application/x-www-form-urlencoded"); conn.setRequestProperty("Accept", "application/json")
                val params = "grant_type=authorization_code&code=" + URLDecoder.decode(code, "UTF-8") + "&client_id=$CLIENT_ID&redirect_uri=" + Uri.encode(REDIRECT_URI)
                conn.outputStream.use { output -> OutputStreamWriter(output).use { writer -> writer.write(params) } }
                val responseCode = conn.responseCode
                val inputStream = if (responseCode in 200..299) conn.inputStream else conn.errorStream
                val response = inputStream?.bufferedReader()?.use { it.readText() } ?: ""
                Log.d(TAG, "Token response: $responseCode - $response")
                if (responseCode in 200..299) {
                    val json = JSONObject(response)
                    val result = DionAuthResult(authorizationId = json.optString("authorization_id", ""), token = json.optString("access_token", ""), expiresIn = json.optLong("expires_in", 3600), userId = json.optString("user_id", ""))
                    if (result.authorizationId.isNotEmpty() && result.token.isNotEmpty()) {
                        // TURN allocation happens before the VPN is up, the core
                        // only reads the prepared file afterwards.
                        val allocation = allocateTurn(result, peer)
                        writeTurnFile(allocation)
                        finished.set(true); cleanup(); handler.post { onSuccess(result) }
                    }
                    else { finishWithError("Неверный ответ от сервера: $response") }
                } else {
                    val errorJson = try { JSONObject(response) } catch (_: Exception) { JSONObject() }
                    val errorMsg = errorJson.optString("error_description", errorJson.optString("error", "Unknown error"))
                    finishWithError("Ошибка получения токена: $errorMsg")
                }
            } catch (e: Exception) { Log.e(TAG, "Token exchange error: ${e.message}", e); finishWithError("Ошибка обмена кода: ${e.message}") }
        }.start()
    }

    private fun finishWithError(message: String) { if (!finished.compareAndSet(false, true)) return; Log.w(TAG, "Auth failed: $message"); cleanup(); handler.post { onError(message) } }

    private fun cleanup() { handler.removeCallbacksAndMessages(null); webView?.destroy(); webView = null; dialog?.dismiss(); dialog = null }

    data class DionAuthResult(val authorizationId: String, val token: String, val expiresIn: Long, val userId: String)
}
