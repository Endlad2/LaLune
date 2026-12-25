// SPDX-License-Identifier: Apache-2.0
import Foundation
import NetworkExtension

/// The app only manages the system VPN; the packet tunnel extension owns the data plane.
final class TunnelSession {
    static let providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "dev.lalune.lalune") + ".tunnel"
    struct StartResult {}
    struct Snapshot {
        var state = "disconnected"
        var phase = "idle"
        var message = ""
        var configId: Int64 = 0
        var tunnelIP = ""
        var rxBytes: UInt64 = 0
        var txBytes: UInt64 = 0
        var rxRate = 0.0
        var txRate = 0.0
        var activeConnections = 0
        var connectedAt: Date?
        var connected: Bool { state == "connected" }
    }
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
        init(_ text: String) { detail = text }
    }

    private let queue = DispatchQueue(label: "lalune.vpn.manager")
    private let log: (String) -> Void
    private let emit: ([String: Any]) -> Void
    private var manager: NETunnelProviderManager?
    private var view = Snapshot()
    private var operation = UUID()
    private var pending: ((Result<StartResult, Error>) -> Void)?
    private var observer: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var statsRequest: UUID?
    private var statsSample: TimeInterval?
    private var foreground = true

    init(log: @escaping (String) -> Void, emit: @escaping ([String: Any]) -> Void) {
        self.log = log
        self.emit = emit
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
            object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in self?.syncStatus() }
        }
        queue.async { [weak self] in self?.restoreManager() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 2)
        timer.setEventHandler { [weak self] in self?.refreshStats() }
        timer.resume()
        self.timer = timer
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        timer?.cancel()
    }

    func setForeground(_ value: Bool) {
        queue.async {
            self.foreground = value
            self.statsSample = nil
            if value { self.syncStatus(); self.refreshStats() }
        }
    }

    func snapshot() -> Snapshot { queue.sync { view } }

    private func restoreManager() {
        let expected = operation
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            self?.queue.async { [weak self] in
                guard let self, self.operation == expected else { return }
                self.manager = managers?.first(where: Self.matchesProvider)
                self.syncStatus()
            }
        }
    }

    private static func matchesProvider(_ item: NETunnelProviderManager) -> Bool {
        (item.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            == providerBundleIdentifier
    }

    static let plainDnsProtocols = ["CSQTT", "CSQTT 2.1.9", "CSQTT 2.5.1", "CSQTTR", "CSQTTR 2.5.2", "RoVS", "Soar", "ToTS"]

    private static func plainDnsIPv4(_ input: String) -> String? {
        let octets = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        let bytes = octets.compactMap { octet -> UInt8? in
            guard (1...3).contains(octet.utf8.count),
                  octet.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return UInt8(octet)
        }
        guard bytes.count == 4 else { return nil }
        return bytes.map { String($0) }.joined(separator: ".")
    }

    func start(config: [String: Any], settings: [String: Any], configId: Int64,
               temporary _: Bool, completion: @escaping (Result<StartResult, Error>) -> Void) {
        queue.async {
            guard self.pending == nil,
                  ![.connected, .connecting, .reasserting, .disconnecting].contains(
                    self.manager?.connection.status ?? .disconnected) else {
                completion(.failure(Failure("VPN уже запущен или меняет состояние")))
                return
            }
            let profileKeys: Set<String> = [
                "protocol", "peer", "password", "hashes", "soarConfig",
                "totsLink", "totsPacketKey", "joreyConfig",
            ]
            let settingsKeys: Set<String> = [
                "protocol", "peer", "password", "vkHashes", "authMode", "workers", "deviceId",
                "fingerprint", "clientIds", "obfs", "turnTransport", "turnHost", "turnPort",
                "vkAuthMode", "captchaMode", "validateVkHashes", "rovsRuntimeToken",
                "ipRoutingMode", "ipRoutingIps", "iosRoutingDomains", "directDomains",
            ]
            let transportProfile = config.filter { profileKeys.contains($0.key) }
            let isToTS = (config["protocol"] as? String)?.uppercased() == "TOTS"
            var transportSettings = settings.filter {
                settingsKeys.contains($0.key) || (isToTS && $0.key.hasPrefix("tots"))
            }
            if let profiles = settings["dns_profiles"] as? [String: Any],
               let value = profiles[String(configId)] {
                guard let dns = value as? [String: Any],
                      dns["dns_type"] as? String == "dns",
                      let address = dns["dns_address"] as? String,
                      let ip = Self.plainDnsIPv4(address) else {
                    completion(.failure(Failure("Укажите IPv4-адрес обычного DNS без порта")))
                    return
                }
                let protocolName = config["protocol"] as? String ?? ""
                if !Self.plainDnsProtocols.contains(where: {
                    $0.caseInsensitiveCompare(protocolName) == .orderedSame
                }) {
                    completion(.failure(Failure("Этот протокол использует собственный DNS")))
                    return
                }
                transportSettings["profileDnsIPv4"] = ip
            }
            guard let data = try? JSONSerialization.data(withJSONObject: [
                "config": transportProfile, "settings": transportSettings, "configId": configId
            ]), data.count <= 256 * 1024 else {
                completion(.failure(Failure("Некорректный или слишком большой профиль VPN")))
                return
            }

            self.operation = UUID()
            let id = self.operation
            self.pending = completion
            self.view = Snapshot()
            self.statsSample = nil
            self.view.configId = configId
            self.setState("connecting", phase: "preparing")
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                self.queue.async {
                    guard self.operation == id else { return }
                    guard error == nil else {
                        self.failStart("Не удалось прочитать системные настройки VPN")
                        return
                    }
                    let manager = managers?.first(where: Self.matchesProvider) ?? NETunnelProviderManager()
                    guard ![.connected, .connecting, .reasserting, .disconnecting].contains(manager.connection.status) else {
                        self.manager = manager
                        self.failStart("VPN уже запущен или меняет состояние")
                        self.syncStatus()
                        return
                    }
                    let proto = NETunnelProviderProtocol()
                    proto.providerBundleIdentifier = Self.providerBundleIdentifier
                    // Display label only. Secrets are sent over startTunnel options, never persisted here.
                    proto.serverAddress = "LaLune"
                    proto.disconnectOnSleep = false
                    manager.protocolConfiguration = proto
                    manager.localizedDescription = "LaLune"
                    manager.isEnabled = true
                    self.manager = manager
                    manager.saveToPreferences { saveError in
                        self.queue.async {
                            guard self.operation == id else { return }
                            guard saveError == nil else {
                                self.failStart("iOS не разрешила сохранить профиль VPN; проверьте подпись и разрешение VPN")
                                return
                            }
                            manager.loadFromPreferences { loadError in
                                self.queue.async {
                                    guard self.operation == id else { return }
                                    guard loadError == nil,
                                          let session = manager.connection as? NETunnelProviderSession else {
                                        self.failStart("iOS не загрузила системный пакетный туннель")
                                        return
                                    }
                                    do {
                                        try session.startTunnel(options: ["request": data as NSData])
                                        self.setState("connecting", phase: "starting")
                                        self.syncStatus()
                                    } catch {
                                        self.failStart("Не удалось запустить системный VPN LaLune")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 80) {
                guard self.operation == id, self.pending != nil else { return }
                self.operation = UUID()
                self.manager?.connection.stopVPNTunnel()
                self.failStart("iOS не запустила VPN за отведённое время")
            }
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        queue.async {
            self.operation = UUID()
            self.finishStart(.failure(Failure("Подключение отменено")))
            if let manager = self.manager {
                manager.connection.stopVPNTunnel()
                self.waitForStop(until: DispatchTime.now() + 15, completion: completion)
            } else {
                self.view = Snapshot()
                self.setState("disconnected", phase: "idle")
                completion?()
            }
        }
    }

    private func waitForStop(until deadline: DispatchTime, completion: (() -> Void)?) {
        syncStatus()
        let status = manager?.connection.status ?? .disconnected
        if status == .disconnected || status == .invalid {
            if view.state != "disconnected" || view.configId != 0 {
                view = Snapshot()
                publish()
            }
            completion?()
            return
        }
        guard DispatchTime.now() < deadline else { return }
        queue.asyncAfter(deadline: .now() + 0.25) { self.waitForStop(until: deadline, completion: completion) }
    }

    private func syncStatus() {
        guard let connection = manager?.connection else { return }
        switch connection.status {
        case .connected:
            // Status notifications are process-wide; do not complete a new
            // operation while its preferences are still being prepared.
            if pending != nil && view.phase == "preparing" { return }
            view.connectedAt = connection.connectedDate ?? view.connectedAt ?? Date()
            setState("connected", phase: "running")
            finishStart(.success(StartResult()))
        case .reasserting:
            if pending != nil && view.phase == "preparing" { return }
            setState("connecting", phase: "reasserting")
        case .connecting:
            if pending == nil || view.phase == "starting" {
                setState("connecting", phase: "establishing")
            }
        case .disconnecting:
            setState("disconnecting", phase: "stopping")
        case .disconnected, .invalid:
            if pending != nil {
                if view.phase == "establishing" {
                    failStart("Системный VPN завершился на этапе подключения")
                }
                return
            }
            statsSample = nil
            if view.state != "error" {
                let changed = view.state != "disconnected" || view.configId != 0
                view = Snapshot()
                if changed { publish() }
            }
        @unknown default:
            setState("error", phase: "unknown", message: "Неизвестный статус системного VPN")
        }
    }

    private func failStart(_ text: String) {
        setState("error", phase: "failed", message: text)
        finishStart(.failure(Failure(text)))
    }

    private func finishStart(_ result: Result<StartResult, Error>) {
        let callback = pending
        pending = nil
        callback?(result)
    }

    private func setState(_ state: String, phase: String, message: String = "") {
        guard view.state != state || view.phase != phase || view.message != message else { return }
        view.state = state
        view.phase = phase
        view.message = message
        log("[VPN] state=\(state), phase=\(phase)"
            + (message.isEmpty ? "" : ", message=\(message)"))
        publish()
    }

    private func publish() {
        emit(["type": "status", "state": view.state, "phase": view.phase,
              "connected": view.connected, "configId": view.configId, "message": view.message,
              "ts": Int(Date().timeIntervalSince1970)])
    }

    private func refreshStats() {
        syncStatus()
        guard foreground, view.connected, statsRequest == nil else { return }
        let id = UUID()
        let currentOperation = operation
        statsRequest = id
        send(command: "stats") { result in
            guard self.statsRequest == id else { return }
            self.statsRequest = nil
            guard self.operation == currentOperation, self.view.connected,
                  case .success(let payload) = result else { return }
            if let configId = payload["configId"] as? NSNumber, configId.int64Value != self.view.configId {
                self.view.configId = configId.int64Value
                self.publish()
            }
            let rx = (payload["rxBytes"] as? NSNumber)?.uint64Value ?? 0
            let tx = (payload["txBytes"] as? NSNumber)?.uint64Value ?? 0
            let time = ProcessInfo.processInfo.systemUptime
            if let previous = self.statsSample, time > previous {
                let elapsed = time - previous
                self.view.rxRate = rx >= self.view.rxBytes ? Double(rx - self.view.rxBytes) / elapsed : 0
                self.view.txRate = tx >= self.view.txBytes ? Double(tx - self.view.txBytes) / elapsed : 0
            }
            self.statsSample = time
            self.view.rxBytes = rx
            self.view.txBytes = tx
            self.view.activeConnections = (payload["activeSessions"] as? NSNumber)?.intValue ?? 0
            self.view.tunnelIP = payload["tunnelIp"] as? String ?? ""
        }
        queue.asyncAfter(deadline: .now() + 3) {
            if self.statsRequest == id {
                self.statsRequest = nil
                self.statsSample = nil
                self.view.rxRate = 0
                self.view.txRate = 0
            }
        }
    }

    func measure(completion: @escaping (Result<Int, Error>) -> Void) {
        queue.async {
            var completed = false
            func finish(_ result: Result<Int, Error>) {
                guard !completed else { return }
                completed = true
                completion(result)
            }
            self.send(command: "measure") { result in
                finish(result.flatMap { payload in
                    guard let latency = payload["latencyMs"] as? Int, latency >= 0 else {
                        return .failure(Failure("Туннель не подтвердил передачу трафика"))
                    }
                    return .success(latency)
                })
            }
            self.queue.asyncAfter(deadline: .now() + 10) {
                finish(.failure(Failure("Туннель не ответил на запрос задержки")))
            }
        }
    }

    private func send(command: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else {
            completion(.failure(Failure("VPN не подключён")))
            return
        }
        do {
            let request = try JSONSerialization.data(withJSONObject: ["command": command])
            try session.sendProviderMessage(request) { data in
                self.queue.async {
                    guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        completion(.failure(Failure("Туннель не ответил")))
                        return
                    }
                    completion(.success(json))
                }
            }
        } catch {
            completion(.failure(Failure("Туннель не принял запрос")))
        }
    }
}
