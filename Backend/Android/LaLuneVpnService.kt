// SPDX-License-Identifier: Apache-2.0
//
// VpnService с TUN + UDP-мост к ядру CSQTT.
//
// package = com.lalune.lalune — тот же, что у MainActivity и Backend.
//
// Порядок подключения:
//   1. Ядро запускается Backend'ом до startForegroundService.
//   2. Ждём 3 подряд строки статистики с «Активных: N>0».
//   3. Сразу поднимаем TUN + UDP-мост и считаем соединение установленным.
//      Отдельной HTTP-проверки работоспособности туннеля больше нет.
//
// Уведомление: отдельный тикер каждые 2 сек обновляет notification,
// чтобы статистика (Активных / Трафик) не "застывала".

package com.lalune.lalune

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.IpPrefix
import android.net.LocalServerSocket
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.FileDescriptor
import java.io.RandomAccessFile
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

class LaLuneVpnService : VpnService() {

    companion object {
        private const val TAG = "LaLune-VPN"
        private const val CHANNEL_ID = "lalune_vpn"
        private const val NOTIFICATION_ID = 1
        private const val ACTION_STOP = "com.lalune.lalune.STOP_FROM_NOTIFICATION"
        private const val CORE_PORT = 52230
        private const val DEFAULT_TUN_IP = "10.66.67.12"
        private const val DEFAULT_DNS_1 = "8.8.8.8"
        private const val DEFAULT_DNS_2 = "8.8.4.4"
        private const val MTU = 1300
        private const val ROVS_MTU = 1040
        private const val REQUIRED_ACTIVE_TICKS = 3
        private const val LOG_POLL_MS = 500L
        private const val TUN_RETRY_DELAY_MS = 1_000L
        /** Периодичность обновления уведомления (2 сек). */
        private const val NOTIFICATION_TICK_MS = 2_000L

        /**
         * Сообщения состояния. UI на ConnectionPage показывает «Туннель спит»
         * по точному совпадению, поэтому строки живут здесь.
         */
        const val MESSAGE_CONNECTED = "Подключено"
        const val MESSAGE_SLEEPING = "Туннель спит"
        const val MESSAGE_REATTACHING = "Возвращаю туннель"

        const val ACTION_STATUS = "com.lalune.lalune.VPN_STATUS"
        const val EXTRA_PROFILE_DNS = "profile_dns"
        const val ACTION_SETTINGS_CHANGED = "com.lalune.lalune.SETTINGS_CHANGED"
        const val SETTING_AUTO_SLEEP = "androidAutoSleepTunnel"
        const val ACTION_LOG = "com.lalune.lalune.VPN_LOG"
        const val EXTRA_CONNECTED = "connected"
        const val EXTRA_STATE = "state"
        const val EXTRA_MESSAGE = "message"
        const val EXTRA_LOG_LINE = "line"
        const val EXTRA_LOG_CORE = "core"

        /**
         * Process-wide snapshot of the last published VPN state. A freshly
         * created Backend (after a restart) reads it so it does not report
         * "disconnected" while the tunnel is actually up.
         */
        /**
         * Real tunnel traffic for the current connection (bytes that passed the TUN
         * device in each direction). Reset by every new connection; read by
         * `/vpn/stats` so the UI can account traffic per subscription.
         */
        val tunTxBytes = java.util.concurrent.atomic.AtomicLong(0)
        val tunRxBytes = java.util.concurrent.atomic.AtomicLong(0)

        data class TotsWorkers(val active: Int = 0, val target: Int = 0,
            val workspace: Int = 0, val max: Int = 0)
        @Volatile var snapshotTotsWorkers = TotsWorkers()
            private set
        private val totsWorkersPattern = Regex("""\b(workers(?:_target|_max|_vk_workspace)?)=(\d+)\b""")
        private val totsAnsiPattern = Regex("\\u001B\\[[0-?]*[ -/]*[@-~]")

        @Volatile var snapshotConnected: Boolean = false
        @Volatile var snapshotTunnelSleeping: Boolean = false
        @Volatile var snapshotActiveSessions: Int = 0
        @Volatile var snapshotSessionId: String = ""
        @Volatile var snapshotConfigId: Long = 0
        /** Протокол активного профиля: WDTToR работает на своём порту. */
        @Volatile var snapshotProtocol: String = ""
        @Volatile var snapshotState: String = "disconnected"
        @Volatile var snapshotMessage: String = ""
        @Volatile private var activeService: LaLuneVpnService? = null

        fun killSwitch(context: Context): Boolean =
            context.getSharedPreferences("vpn_policy", Context.MODE_PRIVATE).getBoolean("kill", false)

        fun setKillSwitch(context: Context, enabled: Boolean) {
            context.getSharedPreferences("vpn_policy", Context.MODE_PRIVATE).edit()
                .putBoolean("kill", enabled).apply()
            activeService?.let {
                if (!enabled && it.guard != null) {
                    if (it.isRunning) it.clearGuard() else it.stopFlow()
                }
                else it.tunnelUpdates.trySend(Unit)
            }
        }

        fun probeTunnelLatency(configId: Long): Long? = activeService?.measureLatency(configId)

        fun notifyStatus(
            ctx: Context,
            connected: Boolean,
            state: String = if (connected) "connected" else "disconnected",
            message: String = if (connected) "Подключено" else "",
        ) {
            val i = Intent(ACTION_STATUS).apply {
                setPackage(ctx.packageName)
                putExtra(EXTRA_CONNECTED, connected)
                putExtra(EXTRA_STATE, state)
                putExtra(EXTRA_MESSAGE, message)
            }
            ctx.sendBroadcast(i)
        }

        fun notifyLog(ctx: Context, line: String, core: Boolean = false) {
            val i = Intent(ACTION_LOG).apply {
                setPackage(ctx.packageName)
                putExtra(EXTRA_LOG_LINE, line)
                putExtra(EXTRA_LOG_CORE, core)
            }
            ctx.sendBroadcast(i)
        }
    }

    @Volatile private var detectedTunIP: String? = null
    @Volatile private var detectedDNS: String? = null
    @Volatile private var activeSessions: Int = 0
    @Volatile private var consecutiveActiveTicks: Int = 0
    @Volatile private var trafficMB: String = "0.00"
    @Volatile private var connectionState: String = "disconnected"
    @Volatile private var connectionMessage: String = ""

    private var vpnInterface: ParcelFileDescriptor? = null
    private var udpSocket: DatagramSocket? = null
    private var packetTransport: ParcelFileDescriptor? = null
    private var packetReader: Job? = null
    private var coreReady = false
    private var packetRuntime: JSONObject? = null
    // Serialized on tunnelMutex. Keep the loopback proxy alive across screen
    // sleep/re-attach; the TUN bridge is recreated with each interface.
    private var soarProxy: Long = 0
    private var soarTun: Long = 0
    private var profileDnsStarted = false
    private var profileDnsJson: String? = null
    private var profileDnsFailure: String? = null
    @Volatile private var isRunning = false
    @Volatile private var tunEstablished = false
    @Volatile private var tunnelGeneration = 0L

    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val tunnelMutex = Mutex()
    private val tunnelUpdates = Channel<Unit>(Channel.CONFLATED)
    private val sleepReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            tunnelUpdates.trySend(Unit)
        }
    }
    private var stopping = false
    /** Последнее прочитанное значение Auto-sleep; нужно тикеру для самопроверки. */
    @Volatile private var autoSleepEnabled = true
    private lateinit var coreManager: CoreManager
    private val latencyProbe = TunnelLatencyProbe()
    private var tunAddress: String? = null
    private var notificationTickerJob: Job? = null
    private var flowJob: Job? = null
    private val bridgeJobs = mutableListOf<Job>()

    override fun onCreate() {
        super.onCreate()
        coreManager = CoreManager(this)
        activeService = this
        autoSleepEnabled = readRoutingSettings().optBoolean(SETTING_AUTO_SLEEP, true)
        startForegroundCompat()
        ContextCompat.registerReceiver(this, sleepReceiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(ACTION_SETTINGS_CHANGED)
        }, ContextCompat.RECEIVER_NOT_EXPORTED)
        scope.launch {
            for (update in tunnelUpdates) {
                while (isActive && !reconcileTunnel()) delay(TUN_RETRY_DELAY_MS)
            }
        }
        notifyLog(this, "[VPN] service created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            "START" -> if (!isRunning && !stopping) {
                profileDnsJson = intent.getStringExtra(EXTRA_PROFILE_DNS)
                profileDnsFailure = null
                notifyLog(this, "[VPN] START received; configId=$snapshotConfigId")
                isRunning = true
                snapshotTunnelSleeping = false
                publishState("connecting", false, "Подключение")
                holdTraffic()
                startFlow()
            }
            "STOP", ACTION_STOP -> stopFlow()
        }
        return START_STICKY
    }

    @Volatile private var guard: ParcelFileDescriptor? = null

    // Replace the VPN before closing the failed transport. No packet reader
    // is attached to this interface. The core itself must be able to retry.
    private fun holdTraffic(): Boolean {
        if (!killSwitch(this) || stopping) return false
        if (guard != null) return true
        guard = runCatching {
            Builder().setSession("LaLune · Kill Switch")
                .addAddress("192.0.2.1", 32).addRoute("0.0.0.0", 0)
                .addAddress("fd00:1::1", 128).addRoute("::", 0)
                .addDisallowedApplication(packageName).establish()
        }.getOrNull()
        if (guard == null) notifyLog(this, "[VPN] Не удалось включить блокировку трафика")
        return guard != null
    }

    private fun clearGuard() {
        runCatching { guard?.close() }
        guard = null
    }

    private fun onTunnelFailure() {
        if (!isRunning || stopping) return
        if (!holdTraffic()) return stopFlow()
        isRunning = false
        flowJob?.cancel()
        notificationTickerJob?.cancel()
        scope.launch {
            tunnelMutex.withLock { releaseSessionLocked() }
            withContext(Dispatchers.Main) {
                if (!stopping && !isRunning) publishState("error", false, "Kill Switch · Трафик заблокирован")
            }
        }
    }

    private fun startFlow() {
        Log.d(TAG, "startFlow")
        // Empty during counter reset, so a concurrent reader cannot associate
        // a previous session ID with the next session's counters.
        snapshotSessionId = ""
        tunTxBytes.set(0)
        tunRxBytes.set(0)
        snapshotActiveSessions = 0
        snapshotTotsWorkers = TotsWorkers()
        activeSessions = 0
        trafficMB = "0.00"
        snapshotSessionId = java.util.UUID.randomUUID().toString()
        flowJob?.cancel()
        flowJob = scope.launch {
            val runtimeFile = File(filesDir, "la-lune/tots_runtime.json")
            packetRuntime = try {
                if (runtimeFile.exists()) JSONObject(runtimeFile.readText()) else null
            } catch (e: Exception) {
                Log.e(TAG, "invalid packet core runtime")
                notifyLog(this@LaLuneVpnService, "[VPN] invalid packet core runtime")
                null
            }
            if (packetRuntime != null) {
                val started = tunnelMutex.withLock {
                    if (!isRunning) return@withLock false
                    val runtime = packetRuntime!!
                    val soarConfig = runtime.optJSONObject("soarConfig")
                    if (soarConfig != null) {
                        runCatching { SoarNative.start(soarConfig.toString(), 0) }
                            .getOrDefault(0).also { soarProxy = it; coreReady = it != 0L }
                        coreReady
                    } else if (runtime.optString("joreyLink").isEmpty()) {
                        // ToTS needs its packet path immediately, just like the
                        // Android VpnService contract expects: create and
                        // configure the TUN before starting the worker pool.
                        // The socketpair bridge stays alive across TUN
                        // generations (auto-sleep), so the core never owns the
                        // VpnService interface directly.
                        val prepared = preparePacketTransport()
                        if (prepared == null) {
                            notifyLog(this@LaLuneVpnService, "[VPN] ToTS packet transport is not available")
                            false
                        } else if (!establishTunLocked(readRoutingSettings())) {
                            runCatching { Os.close(prepared.first) }
                            runCatching { Os.close(prepared.second) }
                            closePacketTransportLocked()
                            false
                        } else {
                            startPacketCoreLocked(runtime, prepared).also { started ->
                                // reconcileTunnel() gates status publishing on
                                // coreReady. The ToTS branch establishes the
                                // TUN first, so without this the tunnel carries
                                // traffic while the UI stays "disconnected".
                                coreReady = started
                                if (!started) teardownTunnelOnlyLocked("ToTS core startup failed")
                            }
                        }
                    } else {
                        startPacketCoreLocked(runtime).also { coreReady = it }
                    }
                }
                if (started) {
                    tunnelUpdates.trySend(Unit)
                } else if (isRunning) {
                    publishState("error", false, "Не удалось запустить $snapshotProtocol")
                    withContext(Dispatchers.Main) { onTunnelFailure() }
                }
            } else {
                val logsFile = File(filesDir, "la-lune/logs.log")
                watchLogsAndManageTunnel(logsFile)
            }
        }
        startNotificationTicker()
    }

    /**
     * Периодически обновляет уведомление — чтобы статистика
     * (Активных / Трафик) не застывала в одном значении.
     */
    private fun startNotificationTicker() {
        notificationTickerJob?.cancel()
        notificationTickerJob = scope.launch {
            while (isActive && isRunning) {
                delay(NOTIFICATION_TICK_MS)
                // ACTION_SCREEN_ON/OFF can be lost (Doze, OEM background
                // limits, receiver registration races). Comparing the real
                // power state with what we published makes the tunnel recover
                // on its own instead of staying "asleep" with the screen on.
                val shouldSleep = autoSleepEnabled && !isDeviceInteractive()
                if (shouldSleep != snapshotTunnelSleeping ||
                    snapshotProtocol.equals(Backend.PROTO_SOAR, ignoreCase = true)) {
                    tunnelUpdates.trySend(Unit)
                }
                updateNotification()
            }
        }
    }

    /** Screen on (or interactive) according to the system. */
    private fun isDeviceInteractive(): Boolean =
        getSystemService(PowerManager::class.java)?.isInteractive ?: true

    private suspend fun watchLogsAndManageTunnel(logsFile: File) = withContext(Dispatchers.IO) {
        var lastOffset = 0L
        Log.d(TAG, "watching ${logsFile.absolutePath}")

        while (isRunning) {
            if (logsFile.exists()) {
                try {
                    RandomAccessFile(logsFile, "r").use { file ->
                        if (file.length() < lastOffset) lastOffset = 0L
                        file.seek(lastOffset)
                        while (file.filePointer < file.length()) {
                            val lineStart = file.filePointer
                            val latin1 = file.readLine() ?: break
                            val lineEnd = file.filePointer
                            // Leave a partially written final line for the next poll.
                            if (lineEnd == file.length() && lineEnd > lineStart) {
                                file.seek(lineEnd - 1)
                                val complete = file.read() == '\n'.code
                                file.seek(lineEnd)
                                if (!complete) {
                                    file.seek(lineStart)
                                    break
                                }
                            }
                            lastOffset = lineEnd
                            val line = String(latin1.toByteArray(Charsets.ISO_8859_1), Charsets.UTF_8)
                            if (line.isBlank()) continue

                            coreManager.parseTunconf(line)?.let { (ip, dns) ->
                                detectedTunIP = ip
                                detectedDNS = dns
                            }

                            coreManager.parseStats(line)?.let { (active, traffic) ->
                                activeSessions = active
                                snapshotActiveSessions = active
                                trafficMB = String.format("%.2f", traffic)
                                updateNotification()

                                if (consecutiveActiveTicks < REQUIRED_ACTIVE_TICKS && isRunning) {
                                    if (active > 0) {
                                        consecutiveActiveTicks++
                                        if (consecutiveActiveTicks == 1) {
                                            publishState("checking", false, "Проверка")
                                        }
                                    } else {
                                        consecutiveActiveTicks = 0
                                        publishState("connecting", false, "Подключение")
                                    }
                                }
                            }
                        }
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "read log: ${e.message}")
                }
            }

            if (consecutiveActiveTicks >= REQUIRED_ACTIVE_TICKS) {
                tunnelMutex.withLock {
                    if (isRunning && !coreReady) {
                        coreReady = true
                        tunnelUpdates.trySend(Unit)
                    }
                }
            }

            delay(LOG_POLL_MS)
        }
    }

    private fun publishState(state: String, connected: Boolean, message: String) {
        val changed = state != connectionState || message != connectionMessage
        connectionState = state
        connectionMessage = message
        snapshotConnected = connected
        snapshotState = state
        snapshotMessage = message
        if (changed || connected) {
            notifyStatus(this, connected, state, message)
            updateNotification()
        }
    }

    private fun readRoutingSettings(): JSONObject {
        return try {
            val file = File(filesDir, "la-lune/settings.json")
            CoreManager.effectiveSettings(if (file.exists()) JSONObject(file.readText()) else JSONObject(), snapshotProtocol)
        } catch (e: Exception) {
            Log.w(TAG, "Unable to read routing settings: ${e.message}")
            JSONObject()
        }
    }

    private fun parseIpPrefix(entry: String): Pair<InetAddress, Int> {
        val value = normalizeIpPrefix(entry)
        val separator = value.lastIndexOf('/')
        require(separator > 0 && separator < value.lastIndex) { "invalid IP/CIDR: $entry" }
        val literal = value.substring(0, separator).trim()
        if (!literal.contains(':')) {
            val prefix = requireNotNull(Ipv4RouteSet.parse(value)) { "invalid IPv4 literal" }
            return prefix.address() to prefix.bits
        }
        require(literal.all { it in "0123456789abcdefABCDEF:." }) { "invalid IPv6 literal" }
        val address = InetAddress.getByName(literal)
        val prefixLength = value.substring(separator + 1).toInt()
        val maxPrefixLength = if (address.address.size == 4) 32 else 128
        require(prefixLength in 0..maxPrefixLength) { "invalid prefix length: $entry" }
        return address to prefixLength
    }

    private fun normalizeIpPrefix(entry: String): String {
        val value = entry.trim()
        require(value.isNotEmpty()) { "empty IP" }
        if (value.contains('/')) return value
        return value + if (value.contains(':')) "/128" else "/32"
    }

    private suspend fun reconcileTunnel(): Boolean = tunnelMutex.withLock {
        if (!isRunning || !coreReady) return@withLock true
        val routing = readRoutingSettings()
        val autoSleep = profileDnsJson == null && !killSwitch(this) &&
            routing.optBoolean(SETTING_AUTO_SLEEP, true)
        autoSleepEnabled = autoSleep
        val interactive = isDeviceInteractive()

        if (autoSleep && !interactive) {
            if (!snapshotTunnelSleeping) {
                snapshotTunnelSleeping = true
                teardownTunnelOnlyLocked("screen off")
                if (isRunning) publishState("connected", true, MESSAGE_SLEEPING)
            }
            return@withLock true
        }

        // Screen is on (or auto-sleep is off): the tunnel must not stay in the
        // sleep state, even when an earlier reattach attempt failed.
        if (snapshotTunnelSleeping) {
            snapshotTunnelSleeping = false
            if (isRunning) publishState("connected", true, MESSAGE_REATTACHING)
        }

        if (tunEstablished && soarTun != 0L && !SoarTunNative.tunRunning(soarTun)) {
            publishState("error", false, "Мост TUN для Soar завершился")
            scope.launch(Dispatchers.Main) { onTunnelFailure() }
            return@withLock true
        }

        if (tunEstablished) {
            if (connectionMessage.isNotEmpty() && connectionMessage != MESSAGE_CONNECTED) {
                publishState("connected", true, MESSAGE_CONNECTED)
            }
            return@withLock true
        }

        if (!establishTunLocked(routing)) {
            profileDnsFailure?.let { message ->
                publishState("error", false, message)
                scope.launch(Dispatchers.Main) { onTunnelFailure() }
                return@withLock true
            }
            if (isRunning && packetRuntime != null && !snapshotConnected) {
                publishState("error", false, "Не удалось создать TUN для $snapshotProtocol")
                scope.launch(Dispatchers.Main) { onTunnelFailure() }
                return@withLock true
            }
            // Keep retrying, but never report the tunnel as asleep while the
            // screen is on: the label must reflect that we are reattaching.
            if (isRunning && connectionMessage != MESSAGE_REATTACHING) {
                publishState("connected", true, MESSAGE_REATTACHING)
            }
            return@withLock false
        }
        snapshotTunnelSleeping = false
        if (isRunning) publishState("connected", true, MESSAGE_CONNECTED)
        true
    }

    private fun establishTunLocked(routing: JSONObject): Boolean {
        Log.d(TAG, "establishTun")

        teardownTunnelOnlyLocked("before establish")
        return try {
            val runtime = packetRuntime
            val isSoar = runtime?.optJSONObject("soarConfig") != null
            val usesPacketCore = runtime != null && !isSoar
            val isJorey = snapshotProtocol.equals(CoreManager.PROTO_JOREY, ignoreCase = true)
            val tunIP = if (usesPacketCore) runtime!!.optString("virtualIp", DEFAULT_TUN_IP) else detectedTunIP ?: DEFAULT_TUN_IP
            val transport = if (usesPacketCore) checkNotNull(packetTransport) else null
            val isRovs = snapshotProtocol.equals(CoreManager.PROTO_ROVS, ignoreCase = true)
            val tunMtu = when {
                runtime != null -> runtime.optInt("mtu", MTU).coerceIn(576, 1400)
                isRovs -> minOf(MTU, ROVS_MTU)
                else -> MTU
            }
            if (isRovs) notifyLog(this, "[VPN] RoVS TUN MTU=$tunMtu")
            val customDns = profileDnsJson?.let(::JSONObject)
            val proxyDnsArgs = customDns?.let(DnsProfile::proxyArgs)
            val dnsList = if (customDns != null) {
                check(!isSoar && !isJorey && routing.optString("ipRoutingMode") != "whitelist" &&
                    routing.optString("ipRoutingIps").isBlank()) { "Пользовательский DNS несовместим с маршрутизацией профиля" }
                if (proxyDnsArgs != null) listOf(DnsUdpPacket.VIRTUAL_IP) else {
                    val address = customDns.optString("dns_address")
                    require(!address.contains('/'))
                    listOf(requireNotNull(Ipv4RouteSet.parse(address)).address().hostAddress!!)
                }
            } else if (isSoar) listOf("198.18.0.1") else if (isJorey) listOf("1.1.1.1") else {
                (detectedDNS ?: "$DEFAULT_DNS_1,$DEFAULT_DNS_2")
                    .split(",").map { it.trim() }.filter { it.isNotEmpty() }
            }

            val builder = Builder()
                .setSession(if (runtime != null) "LaLune · $snapshotProtocol" else "LaLune")
                .setMtu(tunMtu)
                .addAddress(tunIP, 32)

            val configuredIps = routing.optString("ipRoutingIps", "")
                .lines()
                .map { it.substringBefore('#') }
                .flatMap { it.split(',', ';') }
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .distinct()
            val ipMode = routing.optString("ipRoutingMode", "blacklist")
            // The SOCKS bridge maps domain names to virtual addresses. An IP
            // allow-list combined with this mapping would misroute traffic.
            if (isSoar && ipMode == "whitelist") return false
            if (ipMode == "whitelist") {
                // White list: only explicitly listed destination networks enter the VPN.
                configuredIps.forEach { entry ->
                    try {
                        val (address, prefixLength) = parseIpPrefix(entry)
                        builder.addRoute(address, prefixLength)
                    } catch (e: Exception) {
                        Log.w(TAG, "Invalid whitelist IP/CIDR '$entry': ${e.message}")
                    }
                }
                if (configuredIps.isEmpty()) {
                    Log.w(TAG, "IP whitelist is empty: no destination IP routes will be added")
                }
            } else {
                val parsedIps = configuredIps.mapNotNull { entry ->
                    try {
                        parseIpPrefix(entry)
                    } catch (e: IllegalArgumentException) {
                        Log.w(TAG, "Invalid blacklist IP/CIDR: ${e.message}")
                        null
                    } catch (e: java.net.UnknownHostException) {
                        Log.w(TAG, "Invalid blacklist IP/CIDR")
                        null
                    }
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    builder.addRoute(InetAddress.getByName("0.0.0.0"), 0)
                    parsedIps.forEach { (address, prefixLength) ->
                        builder.excludeRoute(IpPrefix(address, prefixLength))
                    }
                } else {
                    val excludedV4 = configuredIps.mapNotNull { Ipv4RouteSet.parse(it) }
                    Ipv4RouteSet.complement(excludedV4).forEach { prefix ->
                        builder.addRoute(prefix.address(), prefix.bits)
                    }
                }
            }

            val appMode = routing.optString("androidAppRoutingMode", "blacklist")
            val appArray = routing.optJSONArray("androidVpnApps") ?: JSONArray()
            val selectedPackages = (0 until appArray.length())
                .mapNotNull { appArray.optString(it).takeIf { name -> name.isNotBlank() } }
                .filter { (!usesPacketCore && !isSoar && proxyDnsArgs == null) || it != packageName }
                .distinct()
            if (appMode == "whitelist") {
                // An untouched Android Builder allow-list means all applications,
                // not an empty set. Fail explicitly rather than widening the policy.
                if (selectedPackages.isEmpty()) {
                    notifyLog(this@LaLuneVpnService, "[VPN] Выберите хотя бы одно приложение для белого списка")
                    return false
                }
                var allowedCount = 0
                selectedPackages.forEach { packageName ->
                    try {
                        builder.addAllowedApplication(packageName)
                        allowedCount++
                    } catch (e: Exception) {
                        Log.w(TAG, "Cannot allow app '$packageName': ${e.message}")
                    }
                }
                if (allowedCount == 0) {
                    Log.e(TAG, "App allow-list has no installed applications")
                    notifyLog(this@LaLuneVpnService, "[VPN] Белый список не содержит доступных приложений")
                    return false
                }
            } else {
                selectedPackages.forEach { packageName ->
                    try {
                        builder.addDisallowedApplication(packageName)
                    } catch (e: Exception) {
                        Log.w(TAG, "Cannot bypass app '$packageName': ${e.message}")
                    }
                }
            }

            if (dnsList.isEmpty()) {
                builder.addDnsServer(DEFAULT_DNS_1)
                builder.addDnsServer(DEFAULT_DNS_2)
            } else {
                dnsList.forEach { builder.addDnsServer(it) }
            }

            if (routing.optString("androidAppRoutingMode", "blacklist") != "whitelist") {
                try {
                    builder.addDisallowedApplication(packageName)
                } catch (e: Exception) {
                    Log.w(TAG, "addDisallowedApplication failed: ${e.message}")
                    // Our resolver socket must stay outside the VPN.
                    if (isSoar) return false
                }
            }

            builder.setBlocking(false)

            if (proxyDnsArgs != null) {
                val ready = LaluneDns.start(proxyDnsArgs)
                profileDnsStarted = true
                notifyLog(this, "[DNS] $ready; запросы Android: IPv4 UDP")
            } else if (customDns != null) {
                notifyLog(this, "[DNS] Обычный IPv4 DNS: ${dnsList.single()}")
            }
            val iface = checkNotNull(builder.establish()) { "Нет разрешения для VPN" }
            vpnInterface = iface

            clearGuard()
            if (isSoar) {
                val handle = runCatching {
                    val port = SoarNative.port(soarProxy)
                    check(port in 1..65535)
                    SoarTunNative.startTun(iface.fd, tunMtu, port)
                }.getOrDefault(0L)
                if (handle == 0L) {
                    iface.close()
                    return false
                }
                soarTun = handle
                tunnelGeneration++
                vpnInterface = iface
                tunAddress = tunIP
                tunEstablished = true
                notifyLog(this, "[VPN] Soar TUN connected; TCP via local SOCKS5")
                return true
            }

            if (transport != null) {
                tunnelGeneration++
                vpnInterface = iface
                tunAddress = tunIP
                tunEstablished = true
                val generation = tunnelGeneration
                bridgeJobs += scope.launch {
                    readTun(iface, generation, if (proxyDnsArgs != null) tunMtu else null) { buf, size -> writePacket(transport, buf, size) }
                }
                notifyLog(this, "[VPN] $snapshotProtocol TUN connected; IP=$tunIP MTU=$tunMtu")
                return true
            }

            // WDTToR принимает сырые IP-пакеты на своём порту (--packet-port),
            // остальные ядра — на общем CORE_PORT.
            val bridgePort = if (snapshotProtocol.equals(CoreManager.PROTO_WDTT, ignoreCase = true)) {
                routing.optInt("wdttLocalPort", CORE_PORT).coerceIn(1024, 65535)
            } else {
                CORE_PORT
            }

            val socket = try {
                DatagramSocket().also { bridge ->
                    // UDP-мост к ядру обязан идти вне VPN, иначе получим рекурсию.
                    if (!protect(bridge)) Log.w(TAG, "protect(UDP bridge) returned false")
                    bridge.connect(InetAddress.getByName("127.0.0.1"), bridgePort)
                }
            } catch (e: Exception) {
                try { iface.close() } catch (_: Exception) {}
                Log.e(TAG, "setupSocket: ${e.message}", e)
                return false
            }

            tunnelGeneration++
            val generation = tunnelGeneration
            vpnInterface = iface
            udpSocket = socket
            tunAddress = tunIP
            tunEstablished = true
            Log.i(TAG, "TUN up: IP=$tunIP, UDP bridge to 127.0.0.1:$bridgePort")

            bridgeJobs += scope.launch {
                readTun(iface, generation, if (proxyDnsArgs != null) tunMtu else null) { buf, size ->
                    socket.send(DatagramPacket(buf, size))
                    true
                }
            }
            bridgeJobs += scope.launch { udpToTun(iface, socket, generation) }
            updateNotification()
            true
        } catch (e: Exception) {
            Log.e(TAG, "establishTun: ${e.message}", e)
            if (profileDnsJson != null) {
                profileDnsFailure = "Не удалось запустить TUN с DNS профиля"
                notifyLog(this, "[DNS] ${profileDnsFailure}: ${e.message ?: e.javaClass.simpleName}")
            }
            if (isRunning) holdTraffic()
            teardownTunnelOnlyLocked("establish failed")
            false
        } catch (e: LinkageError) {
            Log.e(TAG, "establishTun API mismatch", e)
            notifyLog(this, "[VPN] TUN API mismatch: ${e.javaClass.simpleName}")
            if (isRunning) holdTraffic()
            teardownTunnelOnlyLocked("establish API mismatch")
            false
        }
    }

    private fun openPacketPair(local: FileDescriptor, core: FileDescriptor) {
        // Android exposes fcntlInt from API 30. On older releases set nonblocking
        // atomically on both ends. Linux socket flags share the corresponding O_* bits.
        val closeOnExec = if (Build.VERSION.SDK_INT >= 27) OsConstants.O_CLOEXEC else 0x80000 // Linux O_CLOEXEC
        val type = OsConstants.SOCK_DGRAM or closeOnExec
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Os.socketpair(OsConstants.AF_UNIX, type, 0, local, core)
            Os.fcntlInt(local, OsConstants.F_SETFL, OsConstants.O_NONBLOCK)
        } else {
            Os.socketpair(OsConstants.AF_UNIX, type or OsConstants.O_NONBLOCK, 0, local, core)
        }
    }

    /** Keep a packet-oriented endpoint alive across VpnService TUN generations.
     * The ToTS runner uses read/write and epoll on the supplied descriptor;
     * passing the real TUN would let its process keep the interface open. */
    private fun preparePacketTransport(): Pair<FileDescriptor, FileDescriptor>? {
        val localFd = FileDescriptor()
        val coreFd = FileDescriptor()
        return try {
            openPacketPair(localFd, coreFd)
            packetTransport = ParcelFileDescriptor.dup(localFd)
            localFd to coreFd
        } catch (e: Exception) {
            Log.e(TAG, "preparePacketTransport: ${e.message}", e)
            runCatching { if (localFd.valid()) Os.close(localFd) }
            runCatching { if (coreFd.valid()) Os.close(coreFd) }
            closePacketTransportLocked()
            null
        }
    }

    private suspend fun startPacketCoreLocked(
        runtime: JSONObject,
        prepared: Pair<FileDescriptor, FileDescriptor>? = null,
    ): Boolean {
        val joreyLink = runtime.optString("joreyLink").takeIf { it.isNotEmpty() }
        val protocol = if (joreyLink != null) CoreManager.PROTO_JOREY else CoreManager.PROTO_TOTS
        val localFd = prepared?.first ?: FileDescriptor()
        val coreFd = prepared?.second ?: FileDescriptor()
        var ok = false
        try {
            if (prepared == null) {
                openPacketPair(localFd, coreFd)
                packetTransport = ParcelFileDescriptor.dup(localFd)
            }
            val transport = checkNotNull(packetTransport) { "packet transport is not prepared" }
            val fdSocketName = "lalune-${UUID.randomUUID().toString().replace("-", "")}"
            val coreTunReady = CompletableDeferred<Boolean>()
            LocalServerSocket(fdSocketName).use { server ->
                val jsonArgs = runtime.optJSONArray("args") ?: JSONArray()
                val args = MutableList(jsonArgs.length()) { jsonArgs.optString(it) }
                args += if (joreyLink == null) listOf("--tun-fd-socket", fdSocketName) else listOf(fdSocketName)
                if (!coreManager.startCore(protocol, args = args, joreyLink = joreyLink, onLog = { line ->
                        Log.i(TAG, line)
                        notifyLog(this, line, core = true)
                        val plain = totsAnsiPattern.replace(line, "")
                        if (joreyLink == null && (plain.contains("ToTS status", ignoreCase = true) ||
                                plain.contains("ToTS worker pool ready", ignoreCase = true) ||
                                plain.contains("ToTS Android TUN connected", ignoreCase = true))) {
                            val fields = totsWorkersPattern.findAll(plain)
                                .mapNotNull { match -> match.groupValues[2].toIntOrNull()?.let { match.groupValues[1] to it } }
                                .toMap()
                            fields["workers"]?.let { active ->
                                val previous = snapshotTotsWorkers
                                snapshotTotsWorkers = TotsWorkers(
                                    active,
                                    fields["workers_target"] ?: active,
                                    fields["workers_vk_workspace"] ?: previous.workspace,
                                    fields["workers_max"] ?: previous.max,
                                )
                                snapshotActiveSessions = active
                            }
                        }
                        when {
                            plain.contains("ToTS Android TUN connected", ignoreCase = true) ||
                                plain.startsWith("JOREY_TUN_READY ") -> coreTunReady.complete(true)
                            line.contains("[CORE] process exited") -> {
                                if (!coreTunReady.complete(false) && isRunning) {
                                    scope.launch(Dispatchers.Main) { onTunnelFailure() }
                                }
                            }
                            line.startsWith("Error:") -> coreTunReady.complete(false)
                        }
                    })) return false
                val handoff = scope.async {
                    server.accept().use { socket ->
                        // Some Android 10 vendor builds fail to read peer
                        // credentials for an abstract LocalServerSocket. The
                        // socket name is a per-start random UUID and the core
                        // is launched by this process, so a missing credential
                        // must not break the fd handoff.
                        val peerUid = runCatching { socket.peerCredentials.uid }.getOrNull()
                        if (peerUid != null && peerUid != android.os.Process.myUid()) {
                            throw IOException("unexpected packet core socket peer")
                        }
                        socket.setFileDescriptorsForSend(arrayOf(coreFd))
                        socket.outputStream.write(1)
                        socket.outputStream.flush()
                    }
                }
                try {
                    if (withTimeoutOrNull(if (joreyLink == null) 15_000L else 25_000L) { handoff.await() } == null) {
                        throw IOException("$protocol did not request the packet descriptor")
                    }
                } finally {
                    handoff.cancel()
                }
            }
            if (withTimeoutOrNull(15_000) { coreTunReady.await() } != true) {
                throw IOException("$protocol did not confirm packet transport readiness")
            }
            packetReader = scope.launch { readFromPacketCore(transport) }
            ok = true
            return true
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "$protocol packet transport startup failed", e)
            notifyLog(this, "[VPN] $protocol packet transport startup failed: ${e.message.orEmpty()}")
            return false
        } catch (e: LinkageError) {
            // An Android-version API mismatch must turn into a visible tunnel
            // error instead of escaping the service coroutine and killing the
            // app process.
            Log.e(TAG, "$protocol packet transport API mismatch", e)
            notifyLog(this, "[VPN] $protocol packet transport API mismatch: ${e.javaClass.simpleName}")
            return false
        } finally {
            if (localFd.valid()) runCatching { Os.close(localFd) }
            if (coreFd.valid()) runCatching { Os.close(coreFd) }
            if (!ok) {
                coreManager.stopCore()
                closePacketTransportLocked()
            }
        }
    }

    private fun tunnelActive(generation: Long): Boolean =
        isRunning && tunEstablished && generation == tunnelGeneration

    private fun measureLatency(configId: Long): Long? = runBlocking {
        val (source, generation) = tunnelMutex.withLock {
            if (!tunnelActive(tunnelGeneration) || snapshotConfigId != configId) return@runBlocking null
            (tunAddress ?: return@runBlocking null) to tunnelGeneration
        }
        val elapsed = latencyProbe.measure(source) { packet ->
            runBlocking {
                tunnelMutex.withLock {
                    if (!tunnelActive(generation) || snapshotConfigId != configId) {
                        throw IOException("tunnel detached")
                    }
                    val transport = packetTransport
                    if (transport != null) {
                        if (!writePacket(transport, packet, packet.size)) throw IOException("transport busy")
                    } else {
                        val socket = udpSocket ?: throw IOException("transport missing")
                        socket.send(DatagramPacket(packet, packet.size))
                    }
                }
            }
        }
        elapsed.takeIf { tunnelActive(generation) && snapshotConfigId == configId }
    }

    // Nonblocking descriptors let a detach invalidate an old bridge without
    // leaving threads behind in a blocking read or write on that TUN.
    private fun waitForPacket(poll: Array<StructPollfd>): Boolean {
        if (Os.poll(poll, 250) == 0) return false
        if ((poll[0].revents.toInt() and OsConstants.POLLIN) == 0) {
            throw IOException("packet descriptor no longer readable")
        }
        return true
    }

    private fun readPacket(fd: FileDescriptor, buf: ByteArray): Int = try {
        Os.read(fd, buf, 0, buf.size)
    } catch (e: ErrnoException) {
        if (e.errno == OsConstants.EAGAIN || e.errno == OsConstants.EINTR) 0 else throw e
    }

    private fun writePacket(fd: ParcelFileDescriptor, buf: ByteArray, size: Int): Boolean = try {
        Os.write(fd.fileDescriptor, buf, 0, size) == size
    } catch (e: ErrnoException) {
        if (e.errno == OsConstants.EAGAIN || e.errno == OsConstants.EINTR || e.errno == OsConstants.ENOBUFS) {
            false // Best effort, like the UDP bridge.
        } else throw e
    }

    private fun pollRead(fd: FileDescriptor): Array<StructPollfd> = arrayOf(StructPollfd().apply {
        this.fd = fd
        events = OsConstants.POLLIN.toShort()
    })

    private suspend fun readTun(
        iface: ParcelFileDescriptor,
        generation: Long,
        dnsMtu: Int?,
        send: (ByteArray, Int) -> Boolean,
    ) {
        val fd = iface.fileDescriptor
        val poll = pollRead(fd)
        val buf = ByteArray(65535)
        val dnsQueries = if (dnsMtu != null) Channel<DnsUdpPacket.Query>(16) else null
        val dnsWorkers = if (dnsQueries != null && dnsMtu != null) List(4) {
            scope.launch {
                for (query in dnsQueries) {
                    if (!tunnelActive(generation)) break
                    val reply = runCatching { resolveProfileDns(query, dnsMtu) }.getOrNull()
                    if (reply != null && tunnelActive(generation)) {
                        runCatching { writeToTun(iface, reply, reply.size) }
                    }
                }
            }
        } else emptyList()
        try {
            while (tunnelActive(generation)) {
                if (!waitForPacket(poll)) continue
                if (!tunnelActive(generation)) break
                val n = readPacket(fd, buf)
                if (n <= 0 || !tunnelActive(generation)) continue
                if (dnsQueries != null && dnsMtu != null && DnsUdpPacket.targetsResolver(buf, n)) {
                    // Unsupported TCP, fragments, malformed or overloaded requests stay local.
                    DnsUdpPacket.query(buf, n, dnsMtu)?.let { dnsQueries.trySend(it) }
                    continue
                }
                if (send(buf, n)) tunTxBytes.addAndGet(n.toLong())
            }
        } catch (e: Exception) {
            if (tunnelActive(generation)) Log.w(TAG, "TUN -> core: ${e.message}")
        } finally {
            dnsQueries?.cancel()
            dnsWorkers.forEach { it.cancel() }
        }
    }

    private fun resolveProfileDns(query: DnsUdpPacket.Query, mtu: Int): ByteArray? =
        DatagramSocket().use { socket ->
            if (!protect(socket)) return null
            socket.soTimeout = 4000
            socket.connect(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), DnsUdpPacket.LOCAL_PORT)
            socket.send(DatagramPacket(query.dns, query.dns.size))
            // One extra byte detects oversize datagrams; never return a truncated DNS message.
            val answer = DatagramPacket(ByteArray(mtu - 27), mtu - 27)
            socket.receive(answer)
            DnsUdpPacket.reply(query, answer.data, answer.length, mtu)
        }

    private suspend fun readFromPacketCore(transport: ParcelFileDescriptor) {
        val fd = transport.fileDescriptor
        val poll = pollRead(fd)
        val buf = ByteArray(65535)
        try {
            while (isRunning) {
                if (!waitForPacket(poll)) continue
                tunnelMutex.withLock {
                    if (!isRunning) return
                    val n = readPacket(fd, buf)
                    // Keep draining the core even with no TUN so it never stalls.
                    if (n > 0 && tunEstablished) vpnInterface?.let { writeToTun(it, buf, n) }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (isRunning) Log.w(TAG, "ToTS -> TUN: ${e.message}")
        }
    }

    private fun writeToTun(iface: ParcelFileDescriptor, buf: ByteArray, n: Int) {
        if (!latencyProbe.consume(buf, n) && writePacket(iface, buf, n)) tunRxBytes.addAndGet(n.toLong())
    }

    private fun udpToTun(iface: ParcelFileDescriptor, socket: DatagramSocket, generation: Long) {
        val buf = ByteArray(65535)
        val packet = DatagramPacket(buf, buf.size)
        try {
            while (tunnelActive(generation)) {
                packet.length = buf.size
                socket.receive(packet)
                if (tunnelActive(generation)) writeToTun(iface, packet.data, packet.length)
            }
        } catch (e: Exception) {
            if (tunnelActive(generation)) Log.w(TAG, "UDP -> TUN: ${e.message}")
        }
    }

    private fun teardownTunnelOnlyLocked(reason: String) {
        if (tunEstablished || vpnInterface != null || udpSocket != null) {
            Log.i(TAG, "closing TUN only ($reason); core remains running")
        }
        tunnelGeneration++
        tunEstablished = false
        latencyProbe.cancel()
        tunAddress = null
        bridgeJobs.forEach { it.cancel() }
        bridgeJobs.clear()
        udpSocket?.close()
        udpSocket = null
        if (profileDnsStarted) {
            profileDnsStarted = false
            runCatching { LaluneDns.stop() }
        }
        if (soarTun != 0L) {
            SoarTunNative.stopTun(soarTun)
            soarTun = 0L
        }
        runCatching { vpnInterface?.close() }
        vpnInterface = null
    }

    private fun closePacketTransportLocked() {
        packetReader?.cancel()
        packetReader = null
        runCatching { packetTransport?.close() }
        packetTransport = null
    }

    override fun onRevoke() {
        // An actual revoke (including replacement by another VPN) must never
        // get interpreted as a screen sleep and later re-establish the TUN.
        scope.launch(Dispatchers.Main) { stopFlow() }
    }

    private fun stopFlow() {
        if (stopping) return
        stopping = true
        clearGuard()
        isRunning = false
        flowJob?.cancel()
        notificationTickerJob?.cancel()
        scope.launch {
            tunnelMutex.withLock { releaseSessionLocked() }
            withContext(Dispatchers.Main) {
                publishState("disconnected", false, "")
                ServiceCompat.stopForeground(this@LaLuneVpnService, ServiceCompat.STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
    }

    private fun releaseSessionLocked() {
        teardownTunnelOnlyLocked("service stop")
        if (packetRuntime != null) {
            if (packetRuntime?.optJSONObject("soarConfig") == null) coreManager.stopCore()
            runCatching { File(filesDir, "la-lune/tots_runtime.json").delete() }
        }
        if (soarProxy != 0L) {
            SoarNative.stop(soarProxy)
            soarProxy = 0L
        }
        closePacketTransportLocked()
        packetRuntime = null
        coreReady = false
        snapshotTunnelSleeping = false
        snapshotActiveSessions = 0
        snapshotTotsWorkers = TotsWorkers()
    }

    override fun onDestroy() {
        isRunning = false
        clearGuard()
        unregisterReceiver(sleepReceiver)
        tunnelUpdates.close()
        scope.cancel()
        runBlocking(Dispatchers.IO) { tunnelMutex.withLock { releaseSessionLocked() } }
        publishState("disconnected", false, "")
        activeService = null
        snapshotSessionId = ""
        snapshotConfigId = 0
        super.onDestroy()
    }

    private fun totsNotificationText(workers: TotsWorkers, rx: Long, tx: Long): String {
        val count = if (workers.target > 0) "${workers.active}/${workers.target}" else workers.active.toString()
        val mib = 1024.0 * 1024
        val traffic = String.format(java.util.Locale.ROOT, "↓ %.2f · ↑ %.2f МБ", rx / mib, tx / mib)
        return "Воркеры: $count · $traffic"
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(NotificationManager::class.java)
            if (mgr.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID, "LaLune VPN", NotificationManager.IMPORTANCE_LOW
                )
                ch.setShowBadge(false)
                ch.lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                mgr.createNotificationChannel(ch)
            }
        }

        val openIntent = packageManager.getLaunchIntentForPackage(packageName)
        val openPending = PendingIntent.getActivity(
            this, 0, openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val stopIntent = Intent(this, LaLuneVpnService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this, 1, stopIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val isTots = snapshotProtocol.equals(CoreManager.PROTO_TOTS, ignoreCase = true)
        val workers = snapshotTotsWorkers
        val text = when (connectionState) {
            "error" -> connectionMessage
            "checking" -> "Проверка"
            "connected" -> when {
                snapshotTunnelSleeping -> MESSAGE_SLEEPING
                isTots -> totsNotificationText(workers, tunRxBytes.get(), tunTxBytes.get())
                else -> "Активных: $activeSessions | Трафик: $trafficMB МБ"
            }
            else -> "Подключение"
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(if (isTots) "LaLune · ToTS" else "LaLune")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentIntent(openPending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Отключить",
                stopPending
            )
            .build()
    }

    private fun updateNotification() {
        try {
            val mgr = getSystemService(NotificationManager::class.java)
            mgr.notify(NOTIFICATION_ID, buildNotification())
        } catch (e: Exception) {
            Log.w(TAG, "updateNotification: ${e.message}")
        }
    }

    private fun startForegroundCompat() {
        val n = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                ServiceCompat.startForeground(
                    this, NOTIFICATION_ID, n,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                )
            } catch (e: Exception) {
                // Older Android releases can reject an unknown foreground
                // service type before it is masked by the compat helper. Do
                // not let a notification-type check take down the process.
                Log.w(TAG, "startForeground with specialUse failed: ${e.message}")
                startForeground(NOTIFICATION_ID, n)
            }
        } else {
            startForeground(NOTIFICATION_ID, n)
        }
    }
}
