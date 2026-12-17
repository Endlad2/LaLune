// SPDX-License-Identifier: Apache-2.0
//
// iOS tunnel session without NetworkExtension.
//
// The CSQTT/CSQTTR core is linked into the app and started in-process. It
// speaks raw IPv4 over UDP on 127.0.0.1:52230. LaLune bridges those packets
// into a userspace stack (TCP + UDP) and exposes the result as a local SOCKS5
// proxy. The incy app is then asked, through its URL scheme, to route system
// traffic through that proxy. A fake VK call keeps the core's call hash alive
// and gives the process steady network activity.

import Foundation

@available(iOS 16.7, *)
final class TunnelSession {

    // MARK: - Types

    struct StartResult {
        var port: UInt16
        var incyOpened: Bool
        var incyURL: String
    }

    struct Snapshot {
        var state: String
        var phase: String
        var connected: Bool
        var message: String
        var configId: Int64
        var socksPort: UInt16
        var tunnelIP: String
        var rxBytes: UInt64
        var txBytes: UInt64
        var activeConnections: Int
        var incyOpened: Bool
        /// "call" | "playback" | "off" — что именно держит приложение живым.
        var callMode: String
    }

    private let coreListenPort: UInt16 = 52230
    private let log: (String) -> Void
    private let emit: ([String: Any]) -> Void
    private let openURL: (URL) -> Bool

    private let queue = DispatchQueue(label: "lalune.tunnel.session")

    // Guarded by `queue` unless stated otherwise.
    private var state = "disconnected"
    private var phase = "idle"
    private var message = ""
    private var configId: Int64 = 0
    private var protocolName = "CSQTT"
    private var tunnelIP = ""
    private var dnsServers: [String] = []
    private var running = false
    private var coreStarted = false
    private var coreStopPending = false
    private var socksPort: UInt16 = 0
    private var incyOpened = false
    private var temporary = false
    private var callModeEnabled = true
    private var pendingStart: ((Result<StartResult, Error>) -> Void)?
    private var rxBytes: UInt64 = 0
    private var txBytes: UInt64 = 0

    private var pump: PacketPump?
    private var tcpStack: TunnelTcpStack?
    private var udpNat: TunnelUdpNat?
    private var resolver: TunnelResolver?
    private var socksServer: TunnelSocks5Server?
    private var soarProxy: UnsafeMutableRawPointer?
    private var routing: Ipv4Routing?
    private var callKeepAlive: CallKeepAlive?
    private var tickTimer: DispatchSourceTimer?
    private var readyTimer: DispatchSourceTimer?

    /// Tunnel configuration received from the core, shared with its log callback.
    private let readinessLock = NSLock()
    private var readyIP: String?
    private var readyDNS: [String] = []
    private var coreExitCode: Int32?
    private var runGeneration: UInt64 = 0
    private var probeAttempt: UUID?
    private var probeConnection: TunnelTcpConnection?

    init(log: @escaping (String) -> Void,
         emit: @escaping ([String: Any]) -> Void,
         openURL: @escaping (URL) -> Bool) {
        self.log = log
        self.emit = emit
        self.openURL = openURL
    }

    // MARK: - Status

    func snapshot() -> Snapshot {
        queue.sync {
            Snapshot(state: state, phase: phase, connected: state == "connected",
                     message: message, configId: configId, socksPort: socksPort,
                     tunnelIP: tunnelIP, rxBytes: rxBytes, txBytes: txBytes,
                     activeConnections: socksServer?.activeConnections ?? 0,
                     incyOpened: incyOpened,
                     callMode: callKeepAlive?.statusDescription ?? "off")
        }
    }

    /// Re-opens the incy registration URL for an already running session.
    func reapplyIncy(template: String?) -> (Bool, String) {
        queue.sync {
            guard state == "connected", socksPort != 0 else {
                return (false, "VPN is not connected")
            }
            let config = makeIncyConfig(port: socksPort)
            let url = template == nil ? config.routingProfileURL : config.url(template: template)
            guard let url = url else {
                return (false, "cannot build incy url")
            }
            let opened = openURL(url)
            incyOpened = opened
            log("[INCY] \(opened ? "opened" : "could not open") \(url.absoluteString)")
            if opened, template == nil, let connectURL = IncyConfig.connectURL {
                let generation = runGeneration
                queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self, self.running,
                          self.runGeneration == generation else { return }
                    let connected = self.openURL(connectURL)
                    self.incyOpened = connected
                    self.log("[INCY] automatic connect command \(connected ? "sent" : "failed")")
                }
            }
            return (opened, url.absoluteString)
        }
    }

    /// Contents fetched by INCY when it imports the local subscription URL.
    /// It contains no credentials, only the loopback SOCKS address and routing
    /// exceptions derived from the selected peer and built-in service list.
    func incySubscriptionContents() -> String? {
        queue.sync {
            guard state == "connected", socksPort != 0 else { return nil }
            let config = makeIncyConfig(port: socksPort)
            log("[INCY] subscription fetched; local SOCKS port=\(socksPort), " +
                "direct IP rules=\(config.bypassArgument.split(separator: ",").count), " +
                "direct domains=\(config.domainArgument.split(separator: ",").count)")
            return config.subscriptionContents
        }
    }

    // MARK: - Start

    func start(config: [String: Any], settings: [String: Any], configId id: Int64,
               temporary isTemporary: Bool,
               completion: @escaping (Result<StartResult, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard !self.running, !self.coreStarted, !self.coreStopPending else {
                completion(.failure(TunnelError.proxyFailure("Другая сессия VPN ещё завершается")))
                return
            }
            self.configId = id
            self.temporary = isTemporary
            self.runGeneration &+= 1
            self.pendingStart = completion
            self.setState("connecting", "Подключение")
            self.setPhase("validating")
            self.startLocked(config: config, settings: settings, completion: { [weak self] result in
                self?.finishStart(result)
            })
        }
    }

    private func startLocked(config: [String: Any], settings: [String: Any],
                             completion: @escaping (Result<StartResult, Error>) -> Void) {
        let protocolName = (config["protocol"] as? String)
            ?? (settings["protocol"] as? String) ?? "CSQTT"
        let upper = protocolName.uppercased()
        if upper == "SOAR" {
            startSoarLocked(config: config, settings: settings, completion: completion)
            return
        }
        let rovs = upper == "ROVS"
        guard upper.hasPrefix("CSQTT") || rovs else {
            fail("iOS поддерживает только CSQTT/CSQTTR/RoVS/Soar", completion: completion)
            return
        }
        self.protocolName = rovs ? "RoVS" : (upper.hasPrefix("CSQTTR") ? "CSQTTR" : protocolName)
        let authMode = settings["authMode"] as? String ?? "manual"
        let workspace = rovs && authMode == "vkWorkspace"
        let autoVk = rovs && authMode == "autoVk"

        let peer = (config["peer"] as? String ?? settings["peer"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let password = config["password"] as? String ?? settings["password"] as? String ?? ""
        let profileHashes = (config["hashes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hashes = workspace || autoVk ? "" : (profileHashes.isEmpty ? (settings["vkHashes"] as? String ?? "") : profileHashes).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty else { fail("Не выбран CSQTT peer", completion: completion); return }
        guard !password.isEmpty else { fail("Пустой пароль CSQTT", completion: completion); return }
        guard workspace || autoVk || !hashes.isEmpty else { fail("Пустые VK-хеши", completion: completion); return }
        if rovs {
            let token = autoVk ? (settings["rovsRuntimeToken"] as? String ?? "") : ""
            guard !autoVk || !token.isEmpty else { fail("Авторизуйтесь в ВК", completion: completion); return }
            guard rovs_prepare_session(token.cString(using: .utf8)) == 0 else {
                fail("Предыдущая сессия RoVS ещё завершается", completion: completion); return
            }
        }

        let workers = settings["workers"] as? Int ?? 9
        let obfs = settings["obfs"] as? String ?? "video"
        let fingerprint = settings["fingerprint"] as? String ?? "firefox"
        let clientIds = settings["clientIds"] as? String ?? "8202606,6287487"
        let vkAuthMode = workspace ? "workspace" : (autoVk ? "auto_js" : (settings["vkAuthMode"] as? String ?? "vkcalls"))
        let vkHashMode = autoVk ? "auto_js" : "manual"
        let turnHost = settings["turnHost"] as? String ?? ""
        let turnPort = settings["turnPort"] as? String ?? ""
        let captchaMode = settings["captchaMode"] as? String ?? "auto"
        let turnTransport = settings["turnTransport"] as? String ?? "udp"
        let validate = settings["validateVkHashes"] as? Bool ?? false
        self.callModeEnabled = settings["iosCallMode"] as? Bool ?? true
        var extraIPs = Self.splitList(settings["ipRoutingIps"] as? String)
        let extraDomains = Self.splitList(settings["directDomains"] as? String)
        // The core's own peer must stay outside the proxy: incy routes the
        // whole device, including our sockets, so a tunnelled peer would loop
        // the core's transport back into itself.
        if let peerIP = Self.ipv4FromHostPort(peer) {
            extraIPs.append("\(PacketCodec.ipv4String(peerIP))/32")
        }

        // Local networks plus the services our own core depends on (VK calls,
        // CDN, updates) must never be sent through the proxy.
        let routes = Ipv4Routing(localRanges: true, extraCidrs: extraIPs,
                                 extraDomains: extraDomains, includeServices: true)
        self.routing = routes
        self.running = true
        self.resetReadiness()
        // The C log callback has no context pointer, so the sink looks the
        // active session up here before the core starts printing.
        TunnelSession.setActiveSession(self)

        // «Режим звонка» поднимается после старта ядра: до этого процесс и
        // так активен, а сессию звонка лучше держать как можно ближе к
        // моменту, когда приложение уйдёт в фон.

        setPhase("starting-core")
        log("[TUNNEL] start protocol=\(self.protocolName) peer=\(peer) " +
            "workers=\(workers) turnTransport=\(turnTransport) " +
            "incyDirectIPRules=\(routes.bypassCidrs.count) " +
            "incyDirectDomains=\(routes.bypassDomains.count)")

        installCoreLogHandler()

        let directIPs = routes.bypassArgument
        let directDomains = routes.bypassDomains.joined(separator: ",")
        let listen = "127.0.0.1:\(coreListenPort)"
        let csqttr = self.protocolName.uppercased().hasPrefix("CSQTTR")
        let runID = self.runGeneration
        self.coreStarted = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let code: Int32
            if rovs {
                code = rovs_run_extended(
                    peer.cString(using: .utf8), hashes.cString(using: .utf8),
                    password.cString(using: .utf8), listen.cString(using: .utf8),
                    Int32(workers), vkHashMode.cString(using: .utf8),
                    vkAuthMode.cString(using: .utf8), captchaMode.cString(using: .utf8),
                    fingerprint.cString(using: .utf8), clientIds.cString(using: .utf8),
                    obfs.cString(using: .utf8), turnTransport.cString(using: .utf8),
                    "auto".cString(using: .utf8), 0,
                    "".cString(using: .utf8), turnHost.cString(using: .utf8),
                    "".cString(using: .utf8), turnPort.cString(using: .utf8),
                    false, "".cString(using: .utf8),
                    true, false, false, false, directDomains.cString(using: .utf8),
                    true, false, directIPs.cString(using: .utf8), false
                )
            } else if csqttr {
                code = csqttr_run_extended(
                    peer.cString(using: .utf8), hashes.cString(using: .utf8),
                    password.cString(using: .utf8), listen.cString(using: .utf8),
                    Int32(workers), "manual".cString(using: .utf8),
                    vkAuthMode.cString(using: .utf8), captchaMode.cString(using: .utf8),
                    fingerprint.cString(using: .utf8), clientIds.cString(using: .utf8),
                    obfs.cString(using: .utf8), turnTransport.cString(using: .utf8),
                    "auto".cString(using: .utf8), 0,
                    "".cString(using: .utf8), "".cString(using: .utf8),
                    "".cString(using: .utf8), "".cString(using: .utf8),
                    validate, "".cString(using: .utf8),
                    true, false, false, false, directDomains.cString(using: .utf8),
                    true, false, directIPs.cString(using: .utf8), false
                )
            } else {
                code = csqtt_run(
                    peer.cString(using: .utf8), hashes.cString(using: .utf8),
                    password.cString(using: .utf8), listen.cString(using: .utf8),
                    Int32(workers), "manual".cString(using: .utf8),
                    vkAuthMode.cString(using: .utf8), captchaMode.cString(using: .utf8),
                    fingerprint.cString(using: .utf8), clientIds.cString(using: .utf8),
                    obfs.cString(using: .utf8), turnTransport.cString(using: .utf8),
                    "auto".cString(using: .utf8), 0,
                    "".cString(using: .utf8), "".cString(using: .utf8),
                    "".cString(using: .utf8), "".cString(using: .utf8),
                    validate, "".cString(using: .utf8),
                    true, false, false, false, directDomains.cString(using: .utf8),
                    true, false, directIPs.cString(using: .utf8), false
                )
            }
            self?.coreExited(code, generation: runID)
        }

        setPhase("waiting-for-core-config")
        waitForCoreReady(deadline: Date().addingTimeInterval(60)) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                self.teardownLocked()
                self.fail(error.localizedDescription, completion: completion)
            case .success(let ready):
                self.tunnelIP = ready.0
                self.dnsServers = ready.1
                self.bringUpProxy(completion: completion)
            }
        }
    }

    // MARK: - Core readiness

    private func startSoarLocked(config: [String: Any], settings: [String: Any],
                                 completion: @escaping (Result<StartResult, Error>) -> Void) {
        protocolName = "Soar"
        guard !temporary else {
            fail("Проверка задержки Soar в iOS не поддерживается", completion: completion)
            return
        }
        guard let soar = config["soarConfig"] as? [String: Any],
              let resolvers = soar["resolvers"] as? [String], !resolvers.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: soar),
              let json = String(data: data, encoding: .utf8) else {
            fail("Некорректный профиль Soar", completion: completion)
            return
        }
        // Incy's existing bypass list currently accepts IPv4 CIDRs only.
        // Do not start a system tunnel whose resolver sockets could loop.
        var bypass = Self.splitList(settings["ipRoutingIps"] as? String)
        for resolver in resolvers {
            let parts = resolver.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count),
                  let address = PacketCodec.ipv4Address(String(parts[0])),
                  parts.count == 1 || UInt16(parts[1]).map({ $0 != 0 }) == true else {
                fail("Soar с Incy требует IPv4-адреса DNS-резолверов", completion: completion)
                return
            }
            bypass.append("\(PacketCodec.ipv4String(address))/32")
        }
        routesForSoar(bypass: bypass, settings: settings)
        setPhase("starting-socks5")
        guard let handle = json.withCString({ lalune_soar_start($0, IncyConfig.socksPort) }) else {
            fail("Не удалось запустить SOCKS5 для Soar", completion: completion)
            return
        }
        let port = lalune_soar_port(handle)
        guard port == IncyConfig.socksPort else {
            lalune_soar_stop(handle)
            fail("Не удалось открыть локальный порт Soar", completion: completion)
            return
        }
        soarProxy = handle
        socksPort = port
        rxBytes = 0
        txBytes = 0
        running = true
        callModeEnabled = settings["iosCallMode"] as? Bool ?? true
        if callModeEnabled {
            let call = CallKeepAlive(log: { [weak self] line in self?.log(line) })
            if call.start() { callKeepAlive = call }
        }
        openIncy(port: port, requireRouting: true, completion: completion)
    }

    private func routesForSoar(bypass: [String], settings: [String: Any]) {
        routing = Ipv4Routing(localRanges: true, extraCidrs: bypass,
                              extraDomains: Self.splitList(settings["directDomains"] as? String),
                              includeServices: false)
    }

    private func resetReadiness() {
        readinessLock.lock()
        readyIP = nil
        readyDNS = []
        coreExitCode = nil
        readinessLock.unlock()
    }

    private func installCoreLogHandler() {
        let callback: csqtt_log_callback = { pointer in
            guard let pointer = pointer else { return }
            TunnelSession.activeSession()?.ingestCoreLine(String(cString: pointer))
        }
        csqtt_set_log_callback(callback)
        csqttr_set_log_callback(callback)
        rovs_set_log_callback(callback)
    }

    /// Only one session exists at a time; the C callback cannot capture `self`,
    /// so it looks the instance up here.
    private static let activeLock = NSLock()
    private static weak var active: TunnelSession?

    private static func setActiveSession(_ session: TunnelSession?) {
        activeLock.lock()
        active = session
        activeLock.unlock()
    }

    private static func activeSession() -> TunnelSession? {
        activeLock.lock()
        defer { activeLock.unlock() }
        return active
    }

    private func ingestCoreLine(_ line: String) {
        log("[CORE] \(line)")
        let parsed = CoreLogParser.parse(line)
        readinessLock.lock()
        if let ip = parsed.tunIP {
            readyIP = ip
            readyDNS = parsed.dns
        }
        readinessLock.unlock()
    }

    private func coreExited(_ code: Int32, generation: UInt64) {
        readinessLock.lock()
        coreExitCode = code
        readinessLock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.runGeneration == generation else { return }
            self.coreStarted = false
            TunnelSession.setActiveSession(nil)
            guard self.running else { return }
            self.log("[TUNNEL] ядро завершилось с кодом \(code)")
            self.teardownLocked()
            self.setPhase("failed")
            self.setState("error", "Ядро завершилось (код \(code))")
            self.finishStart(.failure(TunnelError.proxyFailure(
                "Ядро завершилось до готовности туннеля (код \(code))")))
        }
    }

    private func waitForCoreReady(deadline: Date,
                                  completion: @escaping (Result<(String, [String]), Error>) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard self.running else {
                timer.cancel()
                completion(.failure(TunnelError.tunnelNotReady))
                return
            }
            self.readinessLock.lock()
            let ip = self.readyIP
            let dns = self.readyDNS
            let exit = self.coreExitCode
            self.readinessLock.unlock()

            // The core's "Активных" counter counts app TCP/UDP connections.
            // It cannot become nonzero until SOCKS5 is running and Incy sends
            // app traffic through it. Waiting for those ticks here deadlocks
            // startup before the proxy is created.
            if let ip = ip {
                timer.cancel()
                self.readyTimer = nil
                completion(.success((ip, dns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : dns)))
                return
            }
            if let exitCode = exit {
                timer.cancel()
                self.readyTimer = nil
                completion(.failure(TunnelError.proxyFailure(
                    "Ядро завершилось до выдачи конфигурации туннеля (код \(exitCode))")))
                return
            }
            if Date() >= deadline {
                timer.cancel()
                self.readyTimer = nil
                completion(.failure(TunnelError.proxyFailure(
                    "Ядро не выдало конфигурацию туннеля за 60 секунд")))
            }
        }
        readyTimer = timer
        timer.resume()
    }

    // MARK: - Proxy bring-up

    private func bringUpProxy(completion: @escaping (Result<StartResult, Error>) -> Void) {
        guard running else {
            completion(.failure(TunnelError.tunnelNotReady))
            return
        }
        guard let localAddress = PacketCodec.ipv4Address(tunnelIP) else {
            teardownLocked()
            fail("Некорректный адрес туннеля: \(tunnelIP)", completion: completion)
            return
        }

        setPhase("starting-packet-bridge")
        let generation = runGeneration
        let pump = PacketPump(host: "127.0.0.1", port: coreListenPort)
        // INCY owns the OS TUN; LaLune can cap its own IPv4/TCP segments.
        // 1040 minus the 20-byte IPv4 and 20-byte TCP headers.
        let tcpMss: UInt16 = protocolName.uppercased() == "ROVS" ? 1000 : 1300
        if tcpMss == 1000 { log("[VPN] RoVS userspace TCP MSS=1000 (IPv4 MTU target 1040)") }
        let tcp = TunnelStackFactory.makeTcpStack(localAddress: localAddress, maxSegmentSize: tcpMss) { packet in
            pump.send(packet)
        }
        let nat = TunnelStackFactory.makeUdpNat(localAddress: localAddress) { packet in
            pump.send(packet)
        }
        pump.onDatagram = { [weak self] packet in
            guard let self = self,
                  let datagram = PacketCodec.parseIPv4(packet) else { return }
            self.counters(for: datagram)
            switch datagram.transport {
            case .tcp:
                tcp.handle(datagram)
            case .udp:
                nat.handle(datagram)
            case .other:
                break
            }
        }
        pump.onStateChange = { [weak self] ready, error in
            guard let self = self else { return }
            if !ready, let error = error {
                self.log("[TUNNEL] UDP bridge failed: \(error)")
                self.queue.async {
                    guard self.running, self.runGeneration == generation else { return }
                    self.teardownLocked()
                    self.setPhase("failed")
                    self.setState("error", "Мост до ядра упал: \(error)")
                    self.finishStart(.failure(TunnelError.proxyFailure(error)))
                    self.stopCoreAfterFailure()
                }
            }
        }
        pump.onSendError = { [weak self] error in
            self?.log("[TUNNEL] UDP send to core failed: \(error)")
        }
        self.pump = pump
        self.tcpStack = tcp
        self.udpNat = nat
        guard pump.start() else {
            teardownLocked()
            fail("Не удалось открыть UDP-мост к ядру", completion: completion)
            return
        }

        startTickTimer()
        // A public TCP probe is diagnostic only: some networks block either
        // probe host even when the user's chosen destination is reachable. Do
        // not leave SOCKS/Incy disconnected while that optional check runs.
        startSocksAndIncy(completion: completion)
        guard running, runGeneration == generation else { return }
        log("[PROBE] advisory TCP check running after SOCKS/Incy startup")
        verifyTunnelDataPlane(stack: tcp, targetIndex: 0,
                              generation: generation) { [weak self] result in
            guard let self = self, self.running,
                  self.runGeneration == generation else { return }
            let stats = pump.statistics
            switch result {
            case .failure(let error):
                self.log("[PROBE] advisory check failed: \(error.localizedDescription); " +
                         "core UDP datagrams tx=\(stats.sentDatagrams) " +
                         "rx=\(stats.receivedDatagrams) sendErrors=\(stats.sendErrors); " +
                         "session remains available for SOCKS traffic")
            case .success:
                self.log("[PROBE] advisory check passed; core UDP datagrams " +
                         "tx=\(stats.sentDatagrams) rx=\(stats.receivedDatagrams) " +
                         "sendErrors=\(stats.sendErrors)")
            }
        }
    }

    /// TUNCONF provides tunnel parameters; it does not prove that packets can
    /// traverse the core. Verify a real TCP handshake before exposing SOCKS5.
    private func verifyTunnelDataPlane(stack: TunnelTcpStack,
                                       targetIndex: Int,
                                       generation: UInt64,
                                       completion: @escaping (Result<Void, Error>) -> Void) {
        let targets: [(String, UInt16)] = [("1.1.1.1", 443), ("8.8.8.8", 443)]
        guard running, runGeneration == generation else { return }
        guard targetIndex < targets.count,
              let address = PacketCodec.ipv4Address(targets[targetIndex].0) else {
            completion(.failure(TunnelError.proxyFailure(
                "Параметры туннеля получены, но контрольный TCP-запрос не прошёл")))
            return
        }

        let target = targets[targetIndex]
        let attempt = UUID()
        probeAttempt = attempt
        log("[PROBE] TCP через ядро → \(target.0):\(target.1)")
        probeConnection = stack.open(
            remote: IPv4Endpoint(address: address, port: target.1), timeout: 6
        ) { [weak self] event in
            guard let self = self else { return }
            self.queue.async {
                guard self.running, self.runGeneration == generation,
                      self.probeAttempt == attempt else { return }
                switch event {
                case .connected:
                    self.probeAttempt = nil
                    self.probeConnection?.abort()
                    self.probeConnection = nil
                    self.log("[PROBE] TCP через ядро успешно")
                    completion(.success(()))
                case .failed(let reason):
                    let stats = self.pump?.statistics
                    self.log("[PROBE] \(target.0):\(target.1) failed: \(reason); " +
                             "core UDP tx=\(stats?.sentDatagrams ?? 0) " +
                             "rx=\(stats?.receivedDatagrams ?? 0) " +
                             "sendErrors=\(stats?.sendErrors ?? 0)")
                    self.probeAttempt = nil
                    self.probeConnection = nil
                    self.verifyTunnelDataPlane(stack: stack,
                                               targetIndex: targetIndex + 1,
                                               generation: generation,
                                               completion: completion)
                case .closed:
                    let stats = self.pump?.statistics
                    self.log("[PROBE] \(target.0):\(target.1) closed before handshake; " +
                             "core UDP tx=\(stats?.sentDatagrams ?? 0) " +
                             "rx=\(stats?.receivedDatagrams ?? 0) " +
                             "sendErrors=\(stats?.sendErrors ?? 0)")
                    self.probeAttempt = nil
                    self.probeConnection = nil
                    self.verifyTunnelDataPlane(stack: stack,
                                               targetIndex: targetIndex + 1,
                                               generation: generation,
                                               completion: completion)
                case .data:
                    break
                }
            }
        }
        queue.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self = self, self.running,
                  self.runGeneration == generation, self.probeAttempt == attempt else { return }
            self.probeAttempt = nil
            self.probeConnection?.abort()
            self.probeConnection = nil
            let stats = self.pump?.statistics
            self.log("[PROBE] \(target.0):\(target.1) TCP timeout; " +
                     "core UDP tx=\(stats?.sentDatagrams ?? 0) " +
                     "rx=\(stats?.receivedDatagrams ?? 0) " +
                     "sendErrors=\(stats?.sendErrors ?? 0)")
            self.verifyTunnelDataPlane(stack: stack,
                                       targetIndex: targetIndex + 1,
                                       generation: generation,
                                       completion: completion)
        }
    }

    private func startSocksAndIncy(completion: @escaping (Result<StartResult, Error>) -> Void) {
        guard let tcp = tcpStack, let nat = udpNat else {
            teardownLocked()
            fail("Стек пакетов не готов", completion: completion)
            return
        }
        setPhase("starting-socks5")
        let resolver = TunnelResolver(nat: nat, servers: dnsServers)
        guard let routes = routing else {
            teardownLocked()
            fail("Не заданы маршруты", completion: completion)
            return
        }
        // INCY keeps a saved SOCKS server between runs. Use the same port on
        // every connect so its stored profile never points at a stale port.
        let socks = TunnelSocks5Server(
            preferredPorts: [IncyConfig.socksPort],
            routing: routes,
            makeStack: { tcp },
            resolver: resolver,
            nat: nat,
            log: { [weak self] line in self?.log(line) }
        )
        let port: UInt16
        do {
            port = try socks.start()
        } catch {
            teardownLocked()
            fail("SOCKS5 не запустился: \(error.localizedDescription)", completion: completion)
            return
        }

        self.resolver = resolver
        self.socksServer = socks
        self.socksPort = port
        log("[PROXY] SOCKS5 на 127.0.0.1:\(port)")

        if callModeEnabled {
            let call = CallKeepAlive(log: { [weak self] line in self?.log(line) })
            if call.start() {
                self.callKeepAlive = call
            } else {
                self.log("[CALL] режим звонка недоступен; продолжаем без него")
            }
        }

        openIncy(port: port, requireRouting: false, completion: completion)
    }

    private func openIncy(port: UInt16, requireRouting: Bool,
                          completion: @escaping (Result<StartResult, Error>) -> Void) {
        setPhase("opening-incy")
        let incy = makeIncyConfig(port: port)
        guard let routingURL = incy.routingProfileURL,
              let connectURL = IncyConfig.connectURL else {
            if requireRouting {
                teardownLocked()
                fail("Не удалось настроить маршруты Soar для Incy", completion: completion)
                return
            }
            setPhase("connected")
            setState("connected", "Прокси запущен; не удалось подготовить команду Incy")
            completion(.success(StartResult(port: port, incyOpened: false, incyURL: "")))
            return
        }

        setPhase("opening-incy-routing")
        let routingOpened = openURL(routingURL)
        log("[INCY] routing profile \(routingOpened ? "sent" : "could not open") " +
            "directIPs=\(incy.bypassArgument.split(separator: ",").count) " +
            "directDomains=\(incy.domainArgument.split(separator: ",").count)")
        if requireRouting, !routingOpened {
            teardownLocked()
            fail("Incy не открыл настройки маршрутизации Soar", completion: completion)
            return
        }
        incyOpened = routingOpened
        setPhase("connecting-incy")

        // Let INCY apply the routing profile before asking it to connect its
        // saved LaLune SOCKS server. This keeps the normal path to one tap in
        // LaLune and avoids reopening the server-import confirmation each run.
        let generation = runGeneration
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.running,
                  self.runGeneration == generation else {
                completion(.failure(TunnelError.tunnelNotReady))
                return
            }
            let connectOpened = self.openURL(connectURL)
            if requireRouting, !connectOpened {
                self.teardownLocked()
                self.fail("Не удалось открыть Incy для Soar", completion: completion)
                return
            }
            self.incyOpened = routingOpened && connectOpened
            self.log("[INCY] automatic connect command \(connectOpened ? "sent" : "failed")")
            self.setPhase("connected")
            self.setState("connected", connectOpened
                ? "Прокси готов; Incy подключается"
                : "Прокси запущен; не удалось запустить Incy")
            completion(.success(StartResult(port: port, incyOpened: self.incyOpened,
                                            incyURL: connectURL.absoluteString)))
        }
    }

    private func makeIncyConfig(port: UInt16) -> IncyConfig {
        let routes = routing ?? Ipv4Routing(localRanges: true, includeServices: true)
        // `bypassCidrs` already contains loopback; IncyConfig dedupes anyway.
        return IncyConfig(host: "127.0.0.1", port: port, name: "LaLune",
                          bypassCidrs: routes.bypassCidrs,
                          bypassDomains: routes.bypassDomains)
    }

    private func counters(for datagram: Ipv4Datagram) {
        switch datagram.transport {
        case .tcp(let segment):
            rxBytes &+= UInt64(segment.payload.count)
        case .udp(let udp):
            rxBytes &+= UInt64(udp.payload.count)
        case .other:
            break
        }
    }

    private func startTickTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.running else { return }
            self.tcpStack?.tick()
        }
        tickTimer = timer
        timer.resume()
    }

    // MARK: - Stop

    func stop(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { completion?(); return }
            guard self.running || self.coreStarted || self.coreStopPending else {
                self.setPhase("idle")
                self.setState("disconnected", "")
                completion?()
                return
            }
            self.finishStart(.failure(TunnelError.tunnelNotReady))
            guard !self.coreStopPending else { completion?(); return }
            self.coreStopPending = self.coreStarted
            self.setPhase("stopping")
            self.setState("disconnecting", "Отключение...")
            self.teardownLocked()
            if !self.coreStopPending {
                self.setPhase("idle")
                self.setState("disconnected", "")
                completion?()
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                if self.protocolName.uppercased() == "ROVS" {
                    _ = rovs_stop()
                    while rovs_status() != 0 { Thread.sleep(forTimeInterval: 0.1) }
                } else if self.protocolName.uppercased().hasPrefix("CSQTTR") {
                    _ = csqttr_stop()
                } else {
                    _ = csqtt_stop()
                }
                self.readinessLock.lock()
                self.coreExitCode = -1
                self.readinessLock.unlock()
                self.queue.async {
                    self.coreStarted = false
                    self.coreStopPending = false
                    TunnelSession.setActiveSession(nil)
                    self.setPhase("idle")
                    self.setState("disconnected", "")
                    self.emit(["type": "status", "state": "disconnected",
                               "connected": false, "configId": 0,
                               "phase": self.phase,
                               "ts": Int(Date().timeIntervalSince1970)])
                    completion?()
                }
            }
        }
    }

    /// Releases every resource of the current session. Called on `queue`.
    private func teardownLocked() {
        probeAttempt = nil
        probeConnection?.abort()
        probeConnection = nil
        tickTimer?.cancel(); tickTimer = nil
        readyTimer?.cancel(); readyTimer = nil
        socksServer?.stop(); socksServer = nil
        if let handle = soarProxy {
            lalune_soar_stop(handle)
            soarProxy = nil
        }
        tcpStack?.closeAll(); tcpStack = nil
        udpNat?.closeAll(); udpNat = nil
        resolver?.clearCache(); resolver = nil
        pump?.stop(); pump = nil
        callKeepAlive?.stop(); callKeepAlive = nil
        running = false
        socksPort = 0
        incyOpened = false
        tunnelIP = ""
        resetReadiness()
    }

    // MARK: - Measurement

    func measure(completion: @escaping (Result<Int, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self = self, self.running, let stack = self.tcpStack else {
                completion(.failure(TunnelError.tunnelNotReady))
                return
            }
            guard let target = PacketCodec.ipv4Address("1.1.1.1") else {
                completion(.failure(TunnelError.invalidPacket("target")))
                return
            }
            let started = Date()
            var finished = false
            // Assigned below; the event closure needs it before the initializer
            // returns, so it is captured through an optional box.
            var connection: TunnelTcpConnection?
            connection = stack.open(remote: IPv4Endpoint(address: target, port: 443),
                                    timeout: 8) { event in
                guard !finished else { return }
                switch event {
                case .connected:
                    finished = true
                    let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
                    connection?.abort()
                    completion(.success(ms))
                case .failed(let detail):
                    finished = true
                    completion(.failure(TunnelError.tcpConnectionFailed(detail)))
                case .closed:
                    finished = true
                    completion(.failure(TunnelError.tcpConnectionFailed("closed before handshake")))
                case .data:
                    break
                }
            }
            // The stack may time out without emitting an event.
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
                guard !finished else { return }
                finished = true
                connection?.abort()
                completion(.failure(TunnelError.tcpTimeout))
            }
        }
    }

    // MARK: - Helpers

    private func setState(_ newState: String, _ newMessage: String) {
        state = newState
        message = newMessage
        emit(["type": "status", "state": newState,
              "connected": newState == "connected", "configId": configId,
              "phase": phase,
              "message": newMessage, "socks5Port": Int(socksPort),
              "ts": Int(Date().timeIntervalSince1970)])
    }

    private func setPhase(_ newPhase: String) {
        guard phase != newPhase else { return }
        phase = newPhase
        log("[TUNNEL] phase=\(newPhase)")
        emit(["type": "status", "state": state,
              "connected": state == "connected", "configId": configId,
              "phase": phase, "message": message,
              "socks5Port": Int(socksPort),
              "ts": Int(Date().timeIntervalSince1970)])
    }

    private func fail(_ text: String,
                      completion: @escaping (Result<StartResult, Error>) -> Void) {
        log("[TUNNEL] startup failed: \(text)")
        setPhase("failed")
        setState("error", text)
        completion(.failure(TunnelError.proxyFailure(text)))
        stopCoreAfterFailure()
    }

    private func finishStart(_ result: Result<StartResult, Error>) {
        guard let completion = pendingStart else { return }
        pendingStart = nil
        completion(result)
    }

    private func stopCoreAfterFailure() {
        guard coreStarted, !coreStopPending else { return }
        coreStopPending = true
        let generation = runGeneration
        let stopCore: () -> Void
        if protocolName.uppercased() == "ROVS" {
            stopCore = {
                _ = rovs_stop()
                while rovs_status() != 0 { Thread.sleep(forTimeInterval: 0.1) }
            }
        } else {
            stopCore = protocolName.uppercased().hasPrefix("CSQTTR")
                ? { _ = csqttr_stop() }
                : { _ = csqtt_stop() }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            stopCore()
            self?.queue.async {
                guard let self = self, self.runGeneration == generation else { return }
                self.coreStarted = false
                self.coreStopPending = false
                TunnelSession.setActiveSession(nil)
            }
        }
    }

    /// `"1.2.3.4:443"` -> 0x01020304; nil for hostnames (they stay in
    /// `serviceDomains` instead).
    private static func ipv4FromHostPort(_ peer: String) -> UInt32? {
        guard let separator = peer.lastIndex(of: ":") else { return nil }
        return PacketCodec.ipv4Address(String(peer[peer.startIndex..<separator]))
    }

    private static func splitList(_ value: String?) -> [String] {
        guard let value = value else { return [] }
        return value
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

}

// MARK: - Core log parsing

/// Parses the structured tunnel parameters printed by the core.
enum CoreLogParser {
    struct Result {
        var tunIP: String?
        var dns: [String] = []
    }

    private static let tunconf = try! NSRegularExpression(
        pattern: #"TUNCONF:([\d.]+):([\d.,]+)"#)
    private static let tunconfAlt = try! NSRegularExpression(
        pattern: #"Tunnel IP:\s*([\d.]+)(?:/\d+)?\s*\|\s*DNS:\s*([\d.,]+)"#,
        options: [.caseInsensitive])
    static func parse(_ line: String) -> Result {
        var result = Result()
        let range = NSRange(line.startIndex..., in: line)
        for regex in [tunconf, tunconfAlt] {
            if let match = regex.firstMatch(in: line, range: range),
               match.numberOfRanges >= 3,
               let ipRange = Range(match.range(at: 1), in: line),
               let dnsRange = Range(match.range(at: 2), in: line) {
                result.tunIP = String(line[ipRange])
                result.dns = String(line[dnsRange])
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                break
            }
        }
        return result
    }
}

/// Small path/token helpers shared with `Backend`.
enum SettingsPaths {
    static let appGroup = "group.com.lalune"

    static var appDir: URL {
        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            let dir = container.appendingPathComponent("la-lune", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("la-lune", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
