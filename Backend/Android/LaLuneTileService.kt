// SPDX-License-Identifier: Apache-2.0
//
// Плитка Quick Settings («шторка»): запускает последний выбранный конфиг и
// отключает активное подключение.
//
// Плитка живёт в том же процессе, что и приложение, но Activity может
// отсутствовать — система создаёт сервис по нажатию, даже если приложение
// было выгружено. Поэтому запуск идёт через тот же backend, что и у UI:
// MainActivity.backendForQuickSettings() поднимает его при необходимости.
// Плитка вызывает тот же VPN lifecycle напрямую, без отдельного HTTP API.
//
// Согласие на VPN (VpnService.prepare) выдаётся только через UI: если его ещё
// нет, плитка открывает приложение, а не пытается запустить туннель молча.

package com.lalune.lalune

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log
import android.widget.Toast
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class LaLuneTileService : TileService() {

    companion object {
        private const val TAG = "LaLune-Tile"
        private val actionPending = AtomicBoolean(false)

        /**
         * Область на весь процесс.
         *
         * Панель Quick Settings закрывается сразу после нажатия, и система
         * может уничтожить этот сервис, пока подключение ещё выполняется.
         * Отменять запрос в этот момент нельзя: backend уже начал работу, а
         * оборванный HTTP-вызов оставил бы плитку в неверном состоянии.
         */
        private val work = CoroutineScope(Dispatchers.IO + SupervisorJob())
    }
    private val main = Handler(Looper.getMainLooper())
    private var statusReceiver: BroadcastReceiver? = null

    // ---------------------------------------------------------------- lifecycle

    override fun onTileAdded() {
        super.onTileAdded()
        updateTile()
    }

    override fun onStartListening() {
        super.onStartListening()
        registerStatusReceiver()
        updateTile()
    }

    override fun onStopListening() {
        unregisterStatusReceiver()
        super.onStopListening()
    }

    override fun onDestroy() {
        unregisterStatusReceiver()
        super.onDestroy()
    }

    // -------------------------------------------------------------------- click

    override fun onClick() {
        if (isLocked) unlockAndRun(::toggle) else toggle()
    }

    private fun toggle() {
        val disconnect = LaLuneVpnService.snapshotConnected
        val transitioning = LaLuneVpnService.snapshotState in listOf("connecting", "checking", "disconnecting")
        if (transitioning || !actionPending.compareAndSet(false, true)) return

        setTileState(active = true, subtitle = if (disconnect) "Отключение…" else "Подключение…")
        work.launch {
            try {
                val backend = MainActivity.backendForQuickSettings(applicationContext)
                if (backend == null) {
                    toast("LaLune: сервис не отвечает")
                    return@launch
                }
                when (val code = backend.toggleFromQuickSettings(disconnect)) {
                    in 200..299, 409 -> Unit
                    403 -> {
                        toast("Разрешите VPN в LaLune")
                        openApp()
                    }
                    404 -> {
                        toast("Выберите конфиг в LaLune")
                        openApp()
                    }
                    else -> {
                        Log.w(TAG, "Quick Settings action failed: $code")
                        toast(if (disconnect) "Не удалось отключиться" else "Не удалось подключиться")
                        if (!disconnect) openApp()
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Quick Settings action failed: ${e.javaClass.simpleName}")
                toast("Не удалось переключить VPN")
            } finally {
                actionPending.set(false)
                main.post { updateTile() }
            }
        }
    }

    // --------------------------------------------------------------------- tile

    private fun updateTile() {
        val state = LaLuneVpnService.snapshotState
        val connected = LaLuneVpnService.snapshotConnected
        val busy = state == "connecting" || state == "checking" ||
            (!connected && (actionPending.get() ||
                (state != "error" && LaLuneVpnService.snapshotConfigId > 0)))
        setTileState(
            active = connected || busy,
            subtitle = when {
                connected && LaLuneVpnService.snapshotTunnelSleeping -> "Туннель спит"
                connected -> "Подключено"
                busy -> "Подключение…"
                state == "error" -> "Ошибка"
                else -> "Отключено"
            },
        )
    }

    private fun setTileState(active: Boolean, subtitle: String) {
        main.post {
            val tile = qsTile ?: return@post
            tile.state = if (active) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            tile.label = "LaLune"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                tile.subtitle = subtitle
            }
            tile.icon = Icon.createWithResource(this, R.drawable.ic_lalune_tile)
            tile.updateTile()
        }
    }

    // ---------------------------------------------------------------- broadcast

    /** Обновляет плитку, пока панель открыта: состояние меняет VpnService. */
    private fun registerStatusReceiver() {
        if (statusReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                updateTile()
            }
        }
        statusReceiver = receiver
        val filter = IntentFilter(LaLuneVpnService.ACTION_STATUS)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(receiver, filter)
            }
        } catch (e: Exception) {
            Log.w(TAG, "registerReceiver failed: ${e.message}")
            statusReceiver = null
        }
    }

    private fun unregisterStatusReceiver() {
        val receiver = statusReceiver ?: return
        statusReceiver = null
        try {
            unregisterReceiver(receiver)
        } catch (_: Exception) {
            // Сервис уже отвязан от контекста — ничего страшного.
        }
    }

    // ------------------------------------------------------------------- helpers

    /** Открывает приложение: нужно для согласия на VPN и выбора профиля. */
    private fun openApp() {
        main.post {
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    startActivityAndCollapse(
                        PendingIntent.getActivity(
                            this,
                            0,
                            intent,
                            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                        )
                    )
                } else {
                    @Suppress("DEPRECATION")
                    startActivityAndCollapse(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "openApp failed: ${e.message}")
            }
        }
    }

    private fun toast(message: String) {
        main.post {
            try {
                Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
            } catch (_: Exception) {
                // Фоновые ограничения могут запретить toast — не критично.
            }
        }
    }

}
