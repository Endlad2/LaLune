// SPDX-License-Identifier: Apache-2.0
//
// LaLune backend для iOS 16.7+.
// HTTP-сервер на 127.0.0.1:1062 в приложении, сетевое ядро в расширении.
//
// Точка входа: Backend.shared.attach(window:).run()
//
// Системный VPN запускается через NetworkExtension.

import Foundation
#if canImport(FoundationNetworking)
// Linux toolchains keep URLSession/URLRequest in a separate module; on iOS this
// import is skipped and Foundation already provides them.
import FoundationNetworking
#endif
import Network
import UIKit
import UserNotifications

@available(iOS 16.7, *)
public final class Backend {

    public static let shared = Backend()

    private let PORT: UInt16 = 1062
    private let HOST = "127.0.0.1"
    private let VERSION = "1.1.15"
    private let APP_GROUP = "group.dev.lalune"
    private let TUNNEL_BUNDLE_ID = "dev.lalune.lalune.tunnel"

    private let DEFAULT_WORKERS = 9
    private let MIN_WORKERS = 1
    private let MAX_WORKERS = 127
    private let DEFAULT_AUTO_API_WORKERS = 9
    private let MIN_AUTO_API_WORKERS = 9
    private let MAX_AUTO_API_WORKERS = 27

    private let VK_API_BASE = "https://api.vk.ru/method/"
    private let VK_API_VERSION = "5.199"

    private var window: UIWindow?

    private var appDir: URL {
        if let c = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: APP_GROUP) {
            let d = c.appendingPathComponent("la-lune", isDirectory: true)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = docs.appendingPathComponent("la-lune", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private var settingsURL: URL { appDir.appendingPathComponent("settings.json") }
    private var deviceIdURL: URL { appDir.appendingPathComponent("device_id.json") }
    private var tokenURL: URL { appDir.appendingPathComponent("token.json") }
    private var logsURL: URL { appDir.appendingPathComponent("logs.log") }
    private var tunnelLogsURL: URL { appDir.appendingPathComponent("tunnel.log") }
    private var configsURL: URL { appDir.appendingPathComponent("configs.json") }
    private var selectedConfigURL: URL { appDir.appendingPathComponent("selected_config.json") }
    private var maxBindingURL: URL { appDir.appendingPathComponent("max-binding.json") }
    private var maxTurnURL: URL { appDir.appendingPathComponent("max-turn.json") }
    private var wbSessionURL: URL { appDir.appendingPathComponent("session.wb-session") }

    // LaLune Auth: the public Soar profile and the site it reaches. The
    // profile is never added to the saved config list.
    private let LALUNE_AUTH_URL = "https://13.143.161.84:8446/"
    private let LALUNE_AUTH_SOAR_LINK =
        "soar://eyJ6b25lIjoic29hci5sYS1sdW5lLnNpdGUiLCJwdWJrZXkiOiJVTEk2UWtQNDd5bHMybzJZNk14aTZCUGxnUFU1YSs1ay9CejRJKy9hTHBjPSIsInJlc29sdmVycyI6WyIxMy4xNDMuMTYxLjg0Il19"
    // VK/MAX domains that the LaLune Auth WebView may open directly while the
    // temporary Soar profile is active (VK OAuth fallback).
    private let LALUNE_AUTH_DIRECT_DOMAINS = [
        "vk.com", "vk.ru", "vk.me", "vkvideo.ru", "userapi.com", "vk-cdn.net",
        "mycdn.me", "id.vk.com", "login.vk.com", "oauth.vk.ru", "reg.vk.com",
        "api.vk.com", "calls.vk.com", "turn.vk.com", "max.ru", "oneme.ru",
        "mail.ru", "vk-portal.net",
    ].joined(separator: ",")
    private var laluneAuthTemporary = false

    private let stateQueue = DispatchQueue(label: "lalune.backend.state", attributes: .concurrent)
    private var logs: [String] = []
    private var eventSubscribers: [UUID: (String) -> Void] = [:]
    private var httpServer: HttpServer?
    private var running = false
    /// Controls the system VPN; the packet tunnel extension owns the core.
    private var tunnel: TunnelSession?
    // Serialize explicit VPN mutations with a measurement's entire lifetime.
    // Recursive because a measurement nests connect/measure/disconnect.
    private let vpnOperation = NSRecursiveLock()
    private var smarttunnelRunning = false
    private var coreDownloading = false
    private var activeCallIds: [String] = []
    private var rovsCallIds: [String] = []

    private var vkWebVC: VkWebViewController?
    private var vkLoginInProgress = false
    private var vkLoginMessage = ""

    // ============================================================
    //  Public API
    // ============================================================

    public func attach(window: UIWindow?) {
        self.window = window
    }

    public func run() {
        guard !running else { log("[BACKEND] already running"); return }
        running = true

        ensureDefaults()
        _ = makeTunnel()

        let server = HttpServer(host: HOST, port: PORT) { [weak self] method, path, body in
            guard let self = self else { return (500, "{}") }
            return self.route(method: method, rawPath: path, body: body)
        } onSseOpen: { [weak self] send in
            guard let self = self else { return UUID() }
            let id = UUID()
            self.stateQueue.async(flags: .barrier) {
                self.eventSubscribers[id] = send
            }
            return id
        } onSseClose: { [weak self] id in
            guard let self = self else { return }
            self.stateQueue.async(flags: .barrier) {
                self.eventSubscribers.removeValue(forKey: id)
            }
        }

        self.httpServer = server
        server.start()
        log("[BACKEND] LaLune iOS backend started on http://\(HOST):\(PORT)")
    }

    /// Recover the control-plane listener without tearing down the data plane.
    func recoverHttpListener(force: Bool = false) {
        if !running {
            run()
            return
        }
        httpServer?.recoverIfNeeded(force: force)
    }

    /// Called from the foreground transition and the API watchdog. A dead
    /// listener must never require killing the whole app: restarting the
    /// listener keeps the existing tunnel/session untouched.
    func ensureRunning() {
        if !running {
            run()
        } else {
            recoverHttpListener(force: true)
        }
    }

    func setForeground(_ value: Bool) {
        tunnel?.setForeground(value)
    }

    /// Called from the VPN notification's "Отключить" action.
    func disconnectFromNotification() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            _ = self.withVpnOperation { self.vpnDisconnect() }
        }
    }

    public func stop() {
        running = false
        tunnel?.stop()
        tunnel = nil
        httpServer?.stop()
        httpServer = nil
    }

    // ============================================================
    //  Router
    // ============================================================

    private func route(method: String, rawPath: String, body: String) -> (Int, String) {
        let qIdx = rawPath.firstIndex(of: "?")
        let path = qIdx.map { String(rawPath[..<$0]) } ?? rawPath
        let query = qIdx.map { String(rawPath[rawPath.index(after: $0)...]) } ?? ""

        if method == "OPTIONS" { return (200, "{}") }

        do {
            switch (method, path) {
            case ("GET", "/ping"):
                return (200, json(["ok": true, "version": VERSION,
                                   "os": "ios", "arch": "arm64", "uptime": 0]))
            case ("GET", "/version"):
                return (200, json(["api": 1, "backend": VERSION,
                                   "core": CoreManager.shared.readLatest(),
                                   "ui": VERSION]))
            case ("POST", "/shutdown"):
                DispatchQueue.main.async { self.stop() }; return (200, json(["ok": true]))

            case ("GET", "/configs"):
                return (200, loadConfigsJson())
            case ("GET", "/configs/selected"):
                return (200, readSelectedConfigJson() ?? "{}")
            case ("PUT", "/configs/selected"):
                if let data = body.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let id = obj["id"] as? Int64 {
                    if let c = findConfig(id: id) {
                        writeSelectedConfig(jsonString(from: c) ?? "{}")
                        return (200, json(["ok": true]))
                    }
                    return (404, err("config not found"))
                } else {
                    clearSelectedConfig()
                    return (200, json(["ok": true]))
                }
            case ("POST", "/configs/parse"):
                let obj = (try? JSONSerialization.jsonObject(
                    with: body.data(using: .utf8) ?? Data()) as? [String: Any])
                let link = obj?["link"] as? String ?? ""
                let protocolName = obj?["protocol"] as? String ?? "CSQTT"
                return (200, jsonString(from: parseLink(link, protocol: protocolName)) ?? "{}")
            case ("POST", "/configs"):
                return createConfig(body: body)

            case ("GET", "/settings"):
                return (200, loadSettingsJson())
            case ("PUT", "/settings"):
                return replaceSettings(body: body)
            case ("PATCH", "/settings"):
                return patchSettings(body: body)
            case ("POST", "/settings/reset"):
                saveSettings(defaultSettings())
                return (200, json(["ok": true]))

            case ("GET", "/device/id"):
                return (200, json(["deviceId": getDeviceId()]))
            case ("POST", "/device/id/regenerate"):
                let new = UUID().uuidString.lowercased()
                updateDeviceId(new)
                return (200, json(["deviceId": new]))
            case ("GET", "/device/info"):
                return (200, json(["os": "ios", "arch": "arm64",
                                   "deviceId": getDeviceId(),
                                   "hostname": UIDevice.current.name,
                                   "cores": ProcessInfo.processInfo.processorCount,
                                   "totalMemMb": Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)]))

            case ("POST", "/vpn/connect"):
                return withVpnOperation { vpnConnect(body: body) }
            case ("POST", "/vpn/disconnect"):
                return withVpnOperation { vpnDisconnect() }
            case ("POST", "/vpn/measure"):
                return withVpnOperation { vpnMeasure(body: body) }
            case ("GET", "/vpn/status"):
                return vpnStatus()
            case ("POST", "/vpn/reconnect"):
                return withVpnOperation {
                    _ = vpnDisconnect()
                    return vpnConnect(body: "{}")
                }
            case ("GET", "/vpn/stats"):
                return vpnStats()
            case ("GET", "/vpn/tunconf"):
                let state = makeTunnel().snapshot()
                return (200, json(["tunnelIp": state.tunnelIP]))

            case ("GET", "/logs"):
                return (200, jsonArrayFromLogs())
            case ("GET", "/logs/tail"):
                let n = Int(queryValue(query, "lines") ?? "100") ?? 100
                return (200, jsonArrayFromLogs(tail: n))
            case ("DELETE", "/logs"):
                stateQueue.async(flags: .barrier) { self.logs.removeAll() }
                try? "".write(to: logsURL, atomically: true, encoding: .utf8)
                try? "".write(to: tunnelLogsURL, atomically: true, encoding: .utf8)
                return (200, json(["ok": true]))
            case ("GET", "/logs/export"):
                return (200, currentLogs().joined(separator: "\n"))

            case ("GET", "/core/version"):
                return (200, json(["version": CoreManager.shared.readLatest()]))
            case ("GET", "/core/latest"):
                return (200, json(["version": CoreManager.shared.fetchLatestVersion() ?? ""]))
            case ("GET", "/core/check"):
                let local = CoreManager.shared.readLatest()
                let remote = CoreManager.shared.fetchLatestVersion() ?? ""
                return (200, json([
                    "hasUpdate": !remote.isEmpty && remote != local,
                    "local": local, "remote": remote
                ]))
            case ("POST", "/core/download/sync"):
                let ok = CoreManager.shared.downloadCore()
                return ok ? (200, json(["ok": true])) : (500, err("download failed"))
            case ("GET", "/core/path"):
                return (200, json(["path": CoreManager.shared.corePath() ?? ""]))
            case ("GET", "/core/protocols"):
                return (200, """
                [{"id":"CSQTT 2.1.9","displayName":"CSQTT 2.1.9","realtime":true,"coreAsset":"embedded"},{"id":"Jorey","displayName":"Jorey","realtime":false,"coreAsset":"embedded"},{"id":"CSQTT","displayName":"CSQTT 2.5.1","repo":"Endlad2/csqtt-core","realtime":true,"description":"Встроенное iOS-ядро CSQTT","coreAsset":"embedded"},{"id":"CSQTTR","displayName":"CSQTTR 2.5.2","repo":"Endlad2/csqttr-core","realtime":true,"description":"Встроенное iOS-ядро CSQTTR","coreAsset":"embedded"},{"id":"RoVS","displayName":"RoVS","repo":"Endlad2/RoVS","realtime":true,"description":"Встроенное iOS-ядро RoVS","coreAsset":"embedded"},{"id":"Soar","displayName":"Soar","repo":"getlantern/soar-rs","realtime":false,"description":"DNS-туннель через системный VPN","coreAsset":"embedded"},{"id":"ToTS","displayName":"ToTS","repo":"Endlad2/ToTS","realtime":false,"description":"Встроенное iOS-ядро ToTS","coreAsset":"embedded"}]
                """)
            case ("DELETE", "/core"):
                if let p = CoreManager.shared.corePath() {
                    try? FileManager.default.removeItem(atPath: p)
                }
                return (200, json(["ok": true]))

            case ("GET", "/update/check"):
                return (200, json(["hasUpdate": false, "remoteTag": "",
                                   "localVersion": VERSION]))
            case ("GET", "/update/url"):
                return (200, json(["url": "https://github.com/Endlad2/LaLune/releases/latest"]))

            case ("GET", "/vk/token/state"):
                return (200, readVkStateJson())
            case ("GET", "/vk/token/raw"):
                return (200, json(["token": readVkToken() ?? ""]))
            case ("GET", "/bindings/state"):
                return (200, bindingsStateJson())
            case ("GET", "/bindings/export"):
                return (200, bindingsExportJson())
            case ("POST", "/bindings/import"):
                return bindingsImport(body)
            case ("POST", "/lalune-auth/start"):
                return laluneAuthStart()
            case ("POST", "/lalune-auth/finish"):
                return laluneAuthFinish()
            case ("POST", "/vk/token/login"):
                return vkLogin()
            case ("POST", "/vk/token/submit"):
                if let data = body.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let token = obj["token"] as? String, !token.isEmpty {
                    var extra: [String: Any] = [:]
                    for key in ["user", "device_id", "expires"] where obj[key] != nil {
                        extra[key] = obj[key]
                    }
                    saveVkToken(token, extra: extra)
                    return (200, json(["ok": true]))
                }
                return (400, err("token empty"))
            case ("GET", "/vk/token/validate"):
                let has = readVkToken() != nil
                return (200, json(["valid": has, "message": has ? "" : "no token"]))
            case ("POST", "/vk/token/fetch/cancel"):
                DispatchQueue.main.async { self.vkWebVC?.dismiss(animated: true) }
                return (200, json(["ok": true]))
            case ("DELETE", "/vk/token"):
                try? FileManager.default.removeItem(at: tokenURL)
                return (200, json(["ok": true]))

            case ("POST", "/vk/calls/start"):
                return vkCallsStart(body: body)
            case ("POST", "/vk/calls/stop"):
                return (200, json(["finished": 0]))
            case ("POST", "/vk/calls/stop-all"):
                let n = activeCallIds.count
                activeCallIds.removeAll()
                return (200, json(["finished": n]))
            case ("GET", "/vk/calls/active"):
                return (200, json(["callIds": activeCallIds]))

            case ("GET", "/smarttunnel/status"):
                return (200, json(["running": smarttunnelRunning]))
            case ("POST", "/smarttunnel/start"):
                smarttunnelRunning = true
                return (200, json(["ok": true]))
            case ("POST", "/smarttunnel/stop"):
                smarttunnelRunning = false
                return (200, json(["ok": true]))
            case ("POST", "/smarttunnel/reload"):
                return (200, json(["ok": true]))
            case ("GET", "/smarttunnel/logs"):
                return (200, "[]")
            case ("GET", "/smarttunnel/args"):
                return (200, "[]")
            case ("PUT", "/smarttunnel/args"):
                return (200, json(["ok": true]))

            case ("GET", "/platform/capabilities"):
                return (200, json([
                    "canShowWebView": true, "canRunTun": true,
                    "canAutoUpdate": false, "canSendNotifications": true,
                    "canOpenExternalUrl": true, "os": "ios", "platform": "mobile",
                    "canSocks5": false, "mode": "native-tun",
                ]))
            case ("POST", "/platform/open-url"):
                if let data = body.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let urlStr = obj["url"] as? String, let url = URL(string: urlStr) {
                    DispatchQueue.main.async { UIApplication.shared.open(url) }
                }
                return (200, json(["ok": true]))
            case ("POST", "/platform/notify"):
                if let data = body.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let title = obj["title"] as? String ?? ""
                    let bodyStr = obj["body"] as? String ?? ""
                    let content = UNMutableNotificationContent()
                    content.title = title; content.body = bodyStr
                    let req = UNNotificationRequest(identifier: UUID().uuidString,
                                                     content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(req)
                }
                return (200, json(["ok": true]))
            case ("POST", "/platform/open-path"):
                return (200, json(["ok": true]))
            case ("POST", "/platform/share"):
                return (200, json(["ok": true]))

            case ("GET", "/debug/state"):
                let snapshot = makeTunnel().snapshot()
                return (200, json([
                    "logCount": currentLogs().count,
                    "appDir": appDir.path,
                    "vpnConnected": snapshot.connected,
                    "vpnState": snapshot.state,
                    "tunnelIp": snapshot.tunnelIP,
                ]))
            case ("POST", "/debug/echo"):
                return (200, body)
            case ("GET", "/debug/config"):
                return (200, json([
                    "appDir": appDir.path, "configsPath": configsURL.path,
                    "settingsPath": settingsURL.path, "logsPath": logsURL.path,
                    "tokenPath": tokenURL.path,
                    "corePath": CoreManager.shared.corePath() ?? ""
                ]))
            case ("POST", "/debug/reload-config"):
                return (200, json(["ok": true]))

            default:
                return (404, err("route not found: \(method) \(path)"))
            }
        } catch {
            return (500, err(error.localizedDescription))
        }
    }

    // ============================================================
    //  Файлы
    // ============================================================

    private func ensureDefaults() {
        // Older builds kept these files inside Application Support. The tunnel
        // extension and the binding UI now share the app group copy.
        if let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            let pairs: [(URL, URL)] = [
                (support.appendingPathComponent("la-lune/max-binding.json"), maxBindingURL),
                (support.appendingPathComponent("session.wb-session"), wbSessionURL),
            ]
            for (source, destination) in pairs {
                guard FileManager.default.fileExists(atPath: source.path),
                      !FileManager.default.fileExists(atPath: destination.path) else { continue }
                try? FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try? FileManager.default.copyItem(at: source, to: destination)
            }
        }
        if !FileManager.default.fileExists(atPath: settingsURL.path) {
            saveSettings(defaultSettings())
        }
        if !FileManager.default.fileExists(atPath: logsURL.path) {
            try? "".write(to: logsURL, atomically: true, encoding: .utf8)
        }
    }

    private func defaultSettings() -> [String: Any] {
        return [
            "peer": "", "vkHashes": "", "vkJsToken": "",
            "workers": DEFAULT_WORKERS, "autoApiWorkers": DEFAULT_AUTO_API_WORKERS,
            "password": "", "obfs": "video", "fingerprint": "firefox",
            "clientIds": "8202606,6287487", "deviceId": getDeviceId(),
            "authMode": "manual", "turnTransport": "udp",
            "turnHost": "", "turnPort": "",
            "captchaMode": "auto", "vkAuthMode": "vkcalls",
            "allowHashRedistribution": false, "validateVkHashes": false,
            "enableSmartTunnel": false, "showCoreLogs": false,
            "shareVpn": false
        ]
    }

    private func loadSettings() -> [String: Any] {
        guard let data = try? Data(contentsOf: settingsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return defaultSettings() }
        var settings = obj
        ["iosCallMode", "iosBackgroundAudio", "iosFakeCall"].forEach {
            settings.removeValue(forKey: $0)
        }
        return settings
    }

    private func loadSettingsJson() -> String {
        var settings = loadSettings()
        settings["dns_supported_types"] = ["dns"]
        settings["dns_supported_protocols"] = TunnelSession.plainDnsProtocols
        return jsonString(from: settings) ?? "{}"
    }

    private func saveSettings(_ s: [String: Any]) {
        var copy = s
        copy["deviceId"] = getDeviceId()
        if let w = copy["workers"] as? Int {
            copy["workers"] = min(max(w, MIN_WORKERS), MAX_WORKERS)
        }
        if let aw = copy["autoApiWorkers"] as? Int {
            copy["autoApiWorkers"] = min(max(aw, MIN_AUTO_API_WORKERS), MAX_AUTO_API_WORKERS)
        }
        if let data = try? JSONSerialization.data(withJSONObject: copy, options: .prettyPrinted) {
            try? data.write(to: settingsURL)
        }
    }

    private func replaceSettings(body: String) -> (Int, String) {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (400, err("bad json")) }
        var replacement = obj
        if replacement["dns_profiles"] == nil {
            replacement["dns_profiles"] = loadSettings()["dns_profiles"]
        }
        saveSettings(replacement)
        return (200, json(["ok": true]))
    }

    private func patchSettings(body: String) -> (Int, String) {
        guard let data = body.data(using: .utf8),
              let patch = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (400, err("bad json")) }
        var s = loadSettings()
        for (k, v) in patch { s[k] = v }
        saveSettings(s)
        return (200, json(["ok": true]))
    }

    /// Stable UUIDv4 persisted separately from editable settings. Read settings
    /// directly only for one-time migration to avoid defaultSettings recursion.
    private func getDeviceId() -> String {
        func canonicalUuid(_ raw: String?) -> String? {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            let expanded: String
            if raw.range(of: "^[0-9a-fA-F]{32}$", options: .regularExpression) != nil {
                let chars = Array(raw)
                expanded = String(chars[0..<8]) + "-" + String(chars[8..<12]) + "-" +
                    String(chars[12..<16]) + "-" + String(chars[16..<20]) + "-" + String(chars[20..<32])
            } else {
                expanded = raw
            }
            guard let uuid = UUID(uuidString: expanded) else { return nil }
            let canonical = uuid.uuidString.lowercased()
            guard canonical.dropFirst(14).first == "4" else { return nil }
            return canonical
        }

        let fromFile: String? = {
            guard let data = try? Data(contentsOf: deviceIdURL),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return canonicalUuid(object["deviceId"] as? String)
        }()
        let legacyId: String? = {
            guard let data = try? Data(contentsOf: settingsURL),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return canonicalUuid(object["deviceId"] as? String)
        }()
        let id = fromFile ?? legacyId ?? UUID().uuidString.lowercased()
        let payload = ["deviceId": id]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
            try? data.write(to: deviceIdURL, options: .atomic)
        }
        return id
    }

    private func updateDeviceId(_ new: String) {
        let canonical = UUID(uuidString: new)?.uuidString.lowercased() ?? UUID().uuidString.lowercased()
        if let data = try? JSONSerialization.data(withJSONObject: ["deviceId": canonical], options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: deviceIdURL, options: .atomic)
        }
        var s = loadSettings()
        s["deviceId"] = canonical
        saveSettings(s)
    }

    private func readVkTokenRecord() -> [String: Any]? {
        guard let data = try? Data(contentsOf: tokenURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    private func readVkToken() -> String? {
        guard let obj = readVkTokenRecord() else { return nil }
        let t = (obj["token"] as? String) ?? (obj["Token"] as? String) ?? ""
        return t.isEmpty ? nil : t
    }

    private func writePrivateJSON(_ object: [String: Any], to url: URL) {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        do {
            // The tunnel extension reads these files while the app is in the
            // background; keep them available after the first unlock.
            try data.write(
                to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
        } catch {
            log("[BIND] cannot write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func saveVkToken(_ token: String, extra: [String: Any] = [:], replace: Bool = false) {
        var record = replace ? [:] : (readVkTokenRecord() ?? [:])
        let iso = ISO8601DateFormatter().string(from: Date())
        record["token"] = token
        record["Token"] = token
        record["SavedAt"] = iso
        if replace || extra.isEmpty {
            record.removeValue(forKey: "user")
            record.removeValue(forKey: "device_id")
            record.removeValue(forKey: "expires")
        }
        for (key, value) in extra where value is String || value is NSNumber {
            record[key] = value
        }
        writePrivateJSON(record, to: tokenURL)
        log("[VK] token saved to \(tokenURL.path)")
    }

    private func isValidVkToken(_ value: String) -> Bool {
        (16...4096).contains(value.count) && !value.contains { $0.isWhitespace }
    }

    private func isValidMaxToken(_ value: String) -> Bool {
        (32...4096).contains(value.count) && !value.contains { $0.isWhitespace }
    }

    private func isValidMaxDevice(_ value: String) -> Bool {
        (4...128).contains(value.count) &&
            !value.contains(where: { $0.isWhitespace || $0 == "|" })
    }

    private func isValidMaxGroup(_ value: String) -> Bool {
        value.range(of: "^-?[0-9]{1,64}$", options: .regularExpression) != nil
    }

    private func stringValue(_ value: Any?) -> String {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private func maxGroupFromURL(_ url: String) -> String? {
        guard let parsed = URL(string: url),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.lowercased(),
              host == "web.max.ru" || host.hasSuffix(".max.ru") else { return nil }
        let segments = parsed.path.split(separator: "/").map(String.init)
        let candidates: [String] = {
            if let first = segments.first {
                if first == "chat" || first == "chats" || first == "c" {
                    if segments.count > 1 { return [segments[1]] }
                } else {
                    return [first]
                }
            }
            return []
        }()
        if let candidate = candidates.first(where: { isValidMaxGroup($0) }) {
            return candidate
        }
        if let query = parsed.query {
            for pair in query.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, ["chat_id", "chatId", "chat", "chat_id_str"].contains(String(parts[0]))
                else { continue }
                let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
                if isValidMaxGroup(value) { return value }
            }
        }
        return nil
    }

    private func readMaxBindingRecord() -> [String: Any]? {
        guard let data = try? Data(contentsOf: maxBindingURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        var record = object
        var group = stringValue(record["group_id"])
        if group.isEmpty, let url = record["group_url"] as? String {
            group = maxGroupFromURL(url) ?? ""
        }
        if group.hasPrefix("https://web.max.ru/") {
            group = String(group.dropFirst("https://web.max.ru/".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard isValidMaxGroup(group) else { return nil }
        // TURN needs a MAX session (web or native), so a group alone is not
        // enough on iOS. Legacy group-only files must be re-bound.
        guard isValidMaxToken(stringValue(record["token"])),
              isValidMaxDevice(stringValue(record["device_id"])) else { return nil }
        record["group_id"] = group
        if (record["group_url"] as? String) == nil {
            record["group_url"] = "https://web.max.ru/\(group)"
        }
        return record
    }

    private func boundState() -> [String: Any] {
        let vkRecord = readVkTokenRecord()
        let vkToken = readVkToken()
        let maxRecord = readMaxBindingRecord()
        let wb = FileManager.default.fileExists(atPath: wbSessionURL.path)
        return [
            "vk": [
                "bound": vkToken != nil,
                "user": stringValue(vkRecord?["user"]),
            ],
            "max": [
                "bound": maxRecord != nil,
                "group_id": stringValue(maxRecord?["group_id"]),
                "group_url": stringValue(maxRecord?["group_url"]),
                "token": maxRecord?["token"] != nil,
                "device_id": maxRecord?["device_id"] != nil,
            ],
            "wb": ["bound": wb],
        ]
    }

    private func bindingsStateJson() -> String {
        json(boundState())
    }

    private func bindingsExportJson() -> String {
        var profile: [String: Any] = ["rawline_accounts": 1]
        if let record = readVkTokenRecord(), let token = readVkToken(), isValidVkToken(token) {
            var entry: [String: Any] = ["slot": 1, "token": token]
            let user = stringValue(record["user"])
            if !user.isEmpty { entry["user"] = user }
            let device = stringValue(record["device_id"])
            if !device.isEmpty { entry["device_id"] = device }
            if let expires = record["expires"] as? NSNumber { entry["expires"] = expires }
            profile["vk"] = [entry]
        }
        if let record = readMaxBindingRecord() {
            var entry: [String: Any] = ["slot": 1, "group": stringValue(record["group_id"])]
            let token = stringValue(record["token"])
            let device = stringValue(record["device_id"])
            if isValidMaxToken(token) { entry["token"] = token }
            if isValidMaxDevice(device) { entry["device_id"] = device }
            if let agent = record["user_agent"] as? [String: Any], !agent.isEmpty {
                entry["user_agent"] = agent
            }
            profile["max"] = [entry]
        }
        return json(profile)
    }

    private func bindingsImport(_ body: String) -> (Int, String) {
        guard let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (400, err("Некорректный профиль привязок")) }
        var profile = root
        if let nested = root["profile"] as? [String: Any] {
            profile = nested
        } else if let text = root["profile"] as? String,
                  let textData = text.data(using: .utf8),
                  let nested = try? JSONSerialization.jsonObject(with: textData) as? [String: Any] {
            profile = nested
        }
        let vkEntries = profile["vk"] as? [[String: Any]] ?? []
        let maxEntries = profile["max"] as? [[String: Any]] ?? []
        var imported: [String] = []

        if let entry = vkEntries.first(where: { !stringValue($0["token"]).isEmpty }) {
            let token = stringValue(entry["token"])
            guard isValidVkToken(token) else {
                return (400, err("Некорректный VK-токен в привязке"))
            }
            var extra: [String: Any] = [:]
            let user = stringValue(entry["user"])
            if !user.isEmpty { extra["user"] = user }
            let device = stringValue(entry["device_id"])
            if !device.isEmpty { extra["device_id"] = device }
            if let expires = entry["expires"] as? NSNumber { extra["expires"] = expires }
            saveVkToken(token, extra: extra, replace: true)
            imported.append("vk")
        }

        if let entry = maxEntries.first {
            var group = stringValue(entry["group"]).isEmpty
                ? stringValue(entry["group_id"]) : stringValue(entry["group"])
            if group.isEmpty, let url = entry["group_url"] as? String {
                group = maxGroupFromURL(url) ?? ""
            }
            if group.hasPrefix("https://web.max.ru/") {
                group = String(group.dropFirst("https://web.max.ru/".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            guard isValidMaxGroup(group) else {
                return (400, err("Некорректная группа MAX в привязке"))
            }
            let token = stringValue(entry["token"])
            let device = stringValue(entry["device_id"])
            guard isValidMaxToken(token) else {
                return (400, err("В привязке MAX нет токена аккаунта"))
            }
            guard isValidMaxDevice(device) else {
                return (400, err("В привязке MAX нет device_id"))
            }
            var record: [String: Any] = [
                "group_url": "https://web.max.ru/\(group)",
                "group_id": group,
                "token": token,
                "device_id": device,
            ]
            if let agent = entry["user_agent"] as? [String: Any], !agent.isEmpty {
                record["user_agent"] = agent
            }
            writePrivateJSON(record, to: maxBindingURL)
            imported.append("max")
        }

        // Any stale TURN assignment belongs to the previous account/group.
        if !imported.isEmpty {
            try? FileManager.default.removeItem(at: maxTurnURL)
        }
        if imported.isEmpty {
            return (400, err("В профиле нет привязок VK или MAX"))
        }
        log("[BIND] imported: \(imported.joined(separator: ", "))")
        return (200, json([
            "ok": true,
            "imported": imported,
            "bound": boundState(),
        ]))
    }

    /// Entry point for bindings arriving through `lalune://bindings?...`
    /// (the Safari script) instead of the local HTTP API.
    func importBindingsProfile(_ profile: String) -> [String: Any] {
        let (status, body) = bindingsImport(profile)
        var result: [String: Any] = [:]
        if let data = body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            result = object
        }
        result["ok"] = status == 200
        if result["message"] == nil {
            result["message"] =
                result["error"] as? String
                ?? (status == 200 ? "Привязки сохранены" : "Не удалось импортировать привязки")
        }
        return result
    }

    private func laluneAuthStart() -> (Int, String) {
        let snapshot = makeTunnel().snapshot()
        if snapshot.connected {
            // A previous LaLune Auth attempt may have been interrupted while
            // the temporary profile (configId 0) was still connected.
            laluneAuthTemporary = snapshot.configId == 0
            return (200, json(["url": LALUNE_AUTH_URL, "temporary": laluneAuthTemporary]))
        }
        guard snapshot.state == "disconnected" || snapshot.state == "error" else {
            return (409, err("Дождитесь завершения текущего подключения VPN"))
        }
        guard var config = parseLinkForTunnel(LALUNE_AUTH_SOAR_LINK, protocol: "Soar"),
              config["soarConfig"] != nil else {
            return (500, err("Публичный профиль Soar недоступен"))
        }
        config["rawLink"] = LALUNE_AUTH_SOAR_LINK
        var settings = loadSettings()
        // LaLune Auth runs all of its traffic through the temporary Soar
        // profile; the server itself only relays the auth site's port.
        settings["ipRoutingMode"] = ""
        settings["ipRoutingIps"] = ""
        // The VK OAuth fallback opens VK's own pages in the WebView. Those
        // domains must use the device's normal network: the public Soar
        // profile only relays the auth site's port, not HTTPS 443.
        settings["iosRoutingDomains"] = LALUNE_AUTH_DIRECT_DOMAINS
        let started = startTunnel(
            config: config, configId: 0, temporary: true, settingsOverride: settings
        )
        guard started.0 == 200 else { return started }
        laluneAuthTemporary = true
        log("[AUTH] temporary Soar profile connected")
        return (200, json(["url": LALUNE_AUTH_URL, "temporary": true]))
    }

    private func laluneAuthFinish() -> (Int, String) {
        var result: (Int, String) = (200, json(["ok": true]))
        if laluneAuthTemporary {
            laluneAuthTemporary = false
            result = vpnDisconnect()
            log("[AUTH] temporary Soar profile disconnected")
        }
        return result
    }

    private func readVkStateJson() -> String {
        let has = readVkToken() != nil
        return json([
            "hasToken": has,
            "fetching": vkLoginInProgress,
            "progress": has ? 100 : (vkLoginInProgress ? 40 : 0),
            "message": has ? "VK token active"
                : (vkLoginInProgress ? vkLoginMessage : "")
        ])
    }

    // ============================================================
    //  Логи
    // ============================================================

    private func currentLogs() -> [String] {
        var out: [String] = []
        stateQueue.sync { out = self.logs }

        if out.count > 1000 {
            out = Array(out.suffix(1000))
        }
        return out
    }

    private func log(_ line: String) {
        print("[LaLune] \(line)")
        stateQueue.async(flags: .barrier) {
            self.logs.append(line)
            if self.logs.count > 1000 { self.logs.removeFirst(self.logs.count - 1000) }
        }
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logsURL) {
                handle.seekToEndOfFile(); handle.write(data); handle.closeFile()
            } else {
                try? data.write(to: logsURL)
            }
        }
        emitEvent(json(["type": "log", "line": line,
                        "ts": Int(Date().timeIntervalSince1970)]))
    }

    private func emitEvent(_ payload: String) {
        stateQueue.sync {
            for (_, send) in self.eventSubscribers { send(payload) }
        }
    }

    private func jsonArrayFromLogs(tail n: Int? = nil) -> String {
        var snap = currentLogs()
        if let n = n, snap.count > n { snap = Array(snap.suffix(n)) }
        if let data = try? JSONSerialization.data(withJSONObject: snap),
           let s = String(data: data, encoding: .utf8) { return s }
        return "[]"
    }

    // ============================================================
    //  Конфиги
    // ============================================================

    private func loadConfigs() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: configsURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return arr
    }

    private func loadConfigsJson() -> String {
        jsonString(from: loadConfigs()) ?? "[]"
    }

    private func saveConfigs(_ arr: [[String: Any]]) {
        if let data = try? JSONSerialization.data(withJSONObject: arr, options: .prettyPrinted) {
            try? data.write(to: configsURL)
        }
    }

    private func findConfig(id: Int64) -> [String: Any]? {
        loadConfigs().first {
            ($0["id"] as? Int64) == id || ($0["id"] as? Int) == Int(id)
        }
    }

    private func createConfig(body: String) -> (Int, String) {
        guard let data = body.data(using: .utf8),
              let b = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (400, err("bad json")) }

        var parsed: [String: Any]
        if let link = b["link"] as? String, !link.isEmpty {
            parsed = parseLink(link, protocol: b["protocol"] as? String ?? "CSQTT")
            if (parsed["protocol"] as? String)?.lowercased() == "soar", parsed["soarConfig"] == nil {
                return (400, err("Invalid Soar profile link"))
            }
            if (parsed["protocol"] as? String)?.lowercased() == "jorey" {
                guard parsed.removeValue(forKey: "joreyConfig") != nil else {
                    return (400, err("Некорректная ссылка Jorey"))
                }
            }
            if (parsed["protocol"] as? String)?.lowercased() == "tots", parsed["totsConfig"] == nil {
                return (400, err("Некорректная ссылка ToTS"))
            }
        } else {
            parsed = [
                "protocol": b["protocol"] as? String ?? "CSQTT",
                "peer": b["peer"] as? String ?? "",
                "password": b["password"] as? String ?? "",
                "hashes": b["hashes"] as? String ?? "",
                "name": b["name"] as? String ?? "",
            ]
        }
        let id = Int64(Date().timeIntervalSince1970 * 1000)
        parsed["id"] = id
        parsed["rawLink"] = b["link"] as? String ?? ""
        var arr = loadConfigs()
        arr.append(parsed)
        saveConfigs(arr)
        return (200, json(["id": id]))
    }

    private func readSelectedConfigJson() -> String? {
        guard let data = try? Data(contentsOf: selectedConfigURL) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func writeSelectedConfig(_ jsonStr: String) {
        try? jsonStr.write(to: selectedConfigURL, atomically: true, encoding: .utf8)
    }

    private func clearSelectedConfig() {
        try? FileManager.default.removeItem(at: selectedConfigURL)
    }

    private func parseLink(_ link: String, protocol protocolName: String = "CSQTT") -> [String: Any] {
        let lower = link.lowercased()
        if lower.hasPrefix("soar://") {
            let encoded = String(link.dropFirst("soar://".count))
            if (1...16384).contains(encoded.utf8.count),
               encoded.range(of: "^[A-Za-z0-9_-]+={0,2}$", options: .regularExpression) != nil {
                let base64 = encoded.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/")
                let padding = (4 - base64.utf8.count % 4) % 4
                if let data = Data(base64Encoded: base64 + String(repeating: "=", count: padding)),
                   let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let zone = config["zone"] as? String, (1...253).contains(zone.utf8.count),
                   zone.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil,
                   let pubkey = config["pubkey"] as? String, (43...44).contains(pubkey.utf8.count),
                   let resolvers = config["resolvers"] as? [String], (1...16).contains(resolvers.count) {
                    return ["protocol": "Soar", "name": zone, "peer": zone, "soarConfig": config]
                }
            }
            return ["protocol": "Soar", "name": "Soar", "peer": ""]
        }
        if lower.hasPrefix("tots://") {
            guard let config = Self.totsConfig(link),
                  let provider = config["provider"] as? String,
                  let peer = config["peer"] as? String else {
                return ["protocol": "ToTS", "name": "ToTS", "peer": ""]
            }
            return ["protocol": "ToTS", "name": "ToTS · \(peer)", "peer": peer,
                    "totsConfig": ["provider": provider, "mtu": config["mtu"] as? Int ?? 1200]]
        }
        if lower.hasPrefix("jorey://") {
            let encoded = String(link.dropFirst("jorey://".count))
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let padding = (4 - encoded.count % 4) % 4
            if encoded.count <= 32768,
               let data = Data(base64Encoded: encoded + String(repeating: "=", count: padding)),
               let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let host = config["wss"] as? String, config["version"] as? Int == 1 {
                return ["protocol": "Jorey", "name": host, "peer": host, "joreyConfig": config]
            }
            return ["protocol": "Jorey", "name": "Jorey", "peer": ""]
        }
        let canonicalProtocol = lower.hasPrefix("rovs://") || protocolName.uppercased() == "ROVS" ? "RoVS" : (lower.hasPrefix("csqttr://") ? "CSQTTR" : protocolName)
        var out: [String: Any] = [
            "protocol": canonicalProtocol, "peer": "", "password": "", "hashes": "", "name": ""
        ]
        let scheme = ["rovs://", "csqttr://", "csqtt://"].first { lower.hasPrefix($0) }
        guard let scheme = scheme else {
            out["peer"] = link
            return out
        }
        let rest = String(link.dropFirst(scheme.count))
        if rest.hasPrefix("connect?") {
            let query = String(rest.dropFirst("connect?".count))
            var host = "", port = "", password = "", hashes = ""
            for kv in query.split(separator: "&") {
                let parts = kv.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let k = String(parts[0]); let v = String(parts[1])
                switch k {
                case "host": host = v
                case "peer": port = v
                case "password": password = v
                case "hashes": hashes = v.replacingOccurrences(of: "+", with: ",")
                default: break
                }
            }
            let peer = "\(host):\(port)"
            out["peer"] = peer; out["password"] = password
            out["hashes"] = hashes; out["name"] = peer
        }
        return out
    }

    // ============================================================
    //  VPN — system NetworkExtension
    // ============================================================

    private func withVpnOperation(_ operation: () -> (Int, String)) -> (Int, String) {
        guard vpnOperation.try() else { return (409, err("VPN operation in progress")) }
        defer { vpnOperation.unlock() }
        return operation()
    }

    private func makeTunnel() -> TunnelSession {
        if let tunnel = tunnel { return tunnel }
        let session = TunnelSession(
            log: { [weak self] line in self?.log(line) },
            emit: { [weak self] event in self?.emitEvent(self?.json(event) ?? "{}") }
        )
        tunnel = session
        return session
    }

    private struct MeasureRequest: Decodable {
        let temporary: Bool
        let configId: Int64?
        let link: String?
        let `protocol`: String?
    }

    /// HTTP-style failure of a profile lookup: keeps the status code so the
    /// caller can answer with the same shape as the other platforms.
    private struct ProfileError: Error {
        let status: Int
        let message: String
    }

    /// Resolves the profile for a connect/measure request. Never mutates the
    /// stored selection for temporary sessions.
    private func resolveProfile(configId: Int64?, link: String?, `protocol`: String?)
        -> Result<([String: Any], Int64), ProfileError> {
        if let link = link?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty {
            guard let parsed = parseLinkForTunnel(link, protocol: `protocol`) else {
                return .failure(ProfileError(status: 400, message: "invalid profile link"))
            }
            return .success((parsed, -1))
        }
        if let id = configId, id > 0 {
            guard let saved = findConfig(id: id) else {
                return .failure(ProfileError(status: 404, message: "profile not found"))
            }
            return .success((saved, id))
        }
        guard let selected = readSelectedConfigJson(),
              let config = try? JSONSerialization.jsonObject(with: Data(selected.utf8)) as? [String: Any]
        else {
            return .failure(ProfileError(status: 400, message: "no config selected"))
        }
        return .success((config, (config["id"] as? NSNumber)?.int64Value ?? 0))
    }

    private static func totsConfig(_ link: String) -> [String: Any]? {
        let prefix = "tots://"
        guard link.lowercased().hasPrefix(prefix) else { return nil }
        let encoded = String(link.dropFirst(prefix.count))
        guard (1...65536).contains(encoded.utf8.count),
              encoded.range(of: "^[A-Za-z0-9_-]+={0,2}$", options: .regularExpression) != nil else { return nil }
        let body = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - body.utf8.count % 4) % 4
        guard let data = Data(base64Encoded: body + String(repeating: "=", count: padding)),
              let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              value["version"] as? Int == 1, let provider = value["provider"] as? String,
              !provider.isEmpty, let peer = value["peer"] as? String, !peer.isEmpty else { return nil }
        return value
    }

    /// Profiles used by the temporary latency check are validated before use.
    private func parseLinkForTunnel(_ link: String, protocol name: String?) -> [String: Any]? {
        let lower = link.lowercased()
        if lower.hasPrefix("jorey://") {
            var parsed = parseLink(link, protocol: "Jorey")
            guard parsed["joreyConfig"] != nil else { return nil }
            parsed["id"] = NSNumber(value: -1)
            return parsed
        }
        if lower.hasPrefix("tots://") {
            var parsed = parseLink(link, protocol: "ToTS")
            guard parsed["totsConfig"] != nil else { return nil }
            parsed["rawLink"] = link
            parsed["id"] = NSNumber(value: -1)
            return parsed
        }
        if lower.hasPrefix("soar://") {
            var parsed = parseLink(link, protocol: "Soar")
            guard parsed["soarConfig"] != nil else { return nil }
            parsed["id"] = NSNumber(value: -1)
            return parsed
        }
        guard ["rovs://connect?", "csqttr://connect?", "csqtt://connect?"].contains(where: { lower.hasPrefix($0) }) else { return nil }
        let parsed = parseLink(link, protocol: name ?? "CSQTT")
        guard let peer = parsed["peer"] as? String,
              let separator = peer.lastIndex(of: ":"), separator != peer.startIndex,
              let port = UInt16(peer[peer.index(after: separator)...]), port > 0 else {
            return nil
        }
        var config = parsed
        config["id"] = NSNumber(value: -1)
        return config
    }

    private func vpnConnect(body: String) -> (Int, String) {
        let snapshot = makeTunnel().snapshot()
        guard snapshot.state == "disconnected" || snapshot.state == "error" else {
            return (409, err("VPN is already \(snapshot.state)"))
        }
        let request = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            ?? [:]
        let requestedId = (request["configId"] as? NSNumber)?.int64Value
        switch resolveProfile(configId: requestedId, link: nil, protocol: nil) {
        case .failure(let failure):
            return (failure.status, err(failure.message))
        case .success(let profile):
            return startTunnel(config: profile.0, configId: profile.1, temporary: false)
        }
    }

    private func startTunnel(config: [String: Any], configId: Int64,
                             temporary: Bool,
                             settingsOverride: [String: Any]? = nil) -> (Int, String) {
        let session = makeTunnel()
        var settings = settingsOverride ?? loadSettings()
        var runtimeConfig = config
        let proto = (config["protocol"] as? String ?? "").uppercased()
        if proto == "CSQTT 2.1.9" {
            settings["deviceId"] = getDeviceId()
        }
        if proto == "JOREY", runtimeConfig["joreyConfig"] == nil {
            if let link = config["rawLink"] as? String {
                runtimeConfig["joreyConfig"] = parseLink(link, protocol: "Jorey")["joreyConfig"]
            }
            guard runtimeConfig["joreyConfig"] != nil else {
                return (400, err("Некорректная ссылка Jorey"))
            }
        }
        if proto == "TOTS" {
            guard let link = config["rawLink"] as? String, Self.totsConfig(link) != nil else {
                return (400, err("Укажите профиль ToTS в формате tots://"))
            }
            // The Rawline binding supplies a VK session token; the Rust bridge
            // uses it in AutoAPI mode or when no explicit call links are set.
            settings["totsRuntimeVkToken"] = readVkToken()
            runtimeConfig["totsLink"] = link
            // Network Extension has a 50 MiB Jetsam budget; the 64 MiB
            // Argon2id KDF must run in the host app. Keep the derived key in
            // the startTunnel options only, never in providerConfiguration.
            var packetKey = [UInt8](repeating: 0, count: 32)
            let keyResult = link.withCString { uri in
                packetKey.withUnsafeMutableBufferPointer { buffer in
                    lalune_tots_derive_key(uri, buffer.baseAddress)
                }
            }
            guard keyResult == 0 else {
                return (500, err("Не удалось подготовить ключ ToTS"))
            }
            runtimeConfig["totsPacketKey"] = Data(packetKey).base64EncodedString()
        }
        let isRovs = proto == "ROVS"
        if isRovs {
            finishRovsCalls()
            let defaults = defaultSettings()
            let nested = settings["rovsSettings"] as? [String: Any] ?? [:]
            for key in ["peer", "password", "vkHashes", "workers", "autoApiWorkers", "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds", "captchaMode", "vkAuthMode", "turnTransport", "turnHost", "turnPort", "validateVkHashes", "allowHashRedistribution", "enableSmartTunnel", "showCoreLogs", "shareVpn", "desktopSocks5Mode", "ipRoutingMode", "ipRoutingIps", "iosRoutingDomains"] {
                settings[key] = nested[key] ?? defaults[key]
            }
            settings["workers"] = min(100, max(5, nested["workers"] as? Int ?? 10))
            settings["autoApiWorkers"] = min(27, max(9, nested["autoApiWorkers"] as? Int ?? 10))
            settings["validateVkHashes"] = false
            let mode = settings["authMode"] as? String ?? "manual"
            switch mode {
            case "autoVk":
                guard let token = readVkToken() else { return (400, err("Авторизуйтесь в ВК")) }
                settings["rovsRuntimeToken"] = token
            case "autoApi":
                guard let token = readVkToken() else { return (400, err("Авторизуйтесь в ВК")) }
                let count = callCountForWorkers(workers: settings["workers"] as? Int ?? 10, aw: settings["autoApiWorkers"] as? Int ?? 10)
                var hashes: [String] = []
                for slot in 0..<count {
                    if slot > 0 { Thread.sleep(forTimeInterval: 0.202) }
                    let (id, hash, code) = startVkCall(token: token)
                    if !hash.isEmpty {
                        hashes.append(hash)
                        if !id.isEmpty { rovsCallIds.append(id) }
                    } else if [4, 5, 27, 28].contains(code) {
                        finishRovsCalls()
                        return (401, err("VK token invalid"))
                    }
                }
                guard !hashes.isEmpty else { return (502, err("АвтоAPI не смог создать звонки")) }
                runtimeConfig["hashes"] = hashes.joined(separator: ",")
            case "vkWorkspace", "manual":
                break
            default:
                return (400, err("Этот режим RoVS пока не поддерживается на iOS"))
            }
        }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<TunnelSession.StartResult, Error>?
        session.start(config: runtimeConfig, settings: settings, configId: configId,
                      temporary: temporary) { outcome in
            result = outcome
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 90) == .success, let outcome = result else {
            session.stop()
            if isRovs { finishRovsCalls() }
            return (504, err("tunnel start timed out"))
        }
        switch outcome {
        case .success:
            if !temporary {
                saveSelectedConfigId(configId)
            }
            log("[VPN] системный туннель подключён")
            return (200, json([
                "ok": true, "status": "connected", "mode": "native-tun",
            ]))
        case .failure(let error):
            if isRovs { finishRovsCalls() }
            let snapshot = session.snapshot()
            return (500, err(snapshot.message.isEmpty ? error.localizedDescription : snapshot.message))
        }
    }

    private func vpnDisconnect() -> (Int, String) {
        let session = makeTunnel()
        let snapshot = session.snapshot()
        guard snapshot.state != "disconnected" else {
            return (200, json(["ok": true]))
        }
        let sem = DispatchSemaphore(value: 0)
        session.stop { sem.signal() }
        guard sem.wait(timeout: .now() + 20) == .success else {
            log("[VPN] disconnect timed out")
            return (504, err("VPN did not disconnect"))
        }
        finishRovsCalls()
        log("[VPN] disconnect")
        return (200, json(["ok": true]))
    }

    private func vpnStatus() -> (Int, String) {
        let snapshot = makeTunnel().snapshot()
        return (200, json([
            "state": snapshot.state,
            "phase": snapshot.phase,
            "connected": snapshot.connected,
            "uptimeSec": snapshot.connectedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0,
            "configId": snapshot.configId,
            "message": snapshot.message,
            "since": snapshot.connectedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "",
            "tunnelIp": snapshot.tunnelIP,
            "rxBytes": snapshot.rxBytes,
            "txBytes": snapshot.txBytes,
            "rxRate": snapshot.rxRate,
            "txRate": snapshot.txRate,
            "activeSessions": snapshot.activeConnections,
            "workers": snapshot.workers,
            "workersTarget": snapshot.workersTarget,
            "workersVk": snapshot.workersVk,
            "workersVkWorkspace": snapshot.workersVkWorkspace,
            "workersMax": snapshot.workersMax,
            "workersJazz": snapshot.workersJazz,
            "workersYaDocs": snapshot.workersYaDocs,
            "workersMailDocs": snapshot.workersMailDocs,
            "workersCups": snapshot.workersCups,
            "platform": "ios",
            "mode": "native-tun",
        ]))
    }

    private func vpnStats() -> (Int, String) {
        let snapshot = makeTunnel().snapshot()
        return (200, json([
            "rxBytes": snapshot.rxBytes, "txBytes": snapshot.txBytes,
            "rxRate": snapshot.rxRate, "txRate": snapshot.txRate,
            "activeSessions": snapshot.activeConnections,
            "workers": snapshot.workers,
            "workersTarget": snapshot.workersTarget,
            "workersVk": snapshot.workersVk,
            "workersVkWorkspace": snapshot.workersVkWorkspace,
            "workersMax": snapshot.workersMax,
            "workersJazz": snapshot.workersJazz,
            "workersYaDocs": snapshot.workersYaDocs,
            "workersMailDocs": snapshot.workersMailDocs,
            "workersCups": snapshot.workersCups,
        ]))
    }

    private func vpnMeasure(body: String) -> (Int, String) {
        guard let request = try? JSONDecoder().decode(MeasureRequest.self, from: Data(body.utf8)) else {
            return (400, err("bad measurement request"))
        }
        let session = makeTunnel()
        if !request.temporary {
            let snapshot = session.snapshot()
            guard snapshot.connected, request.configId == snapshot.configId else {
                return (409, err("requested VPN profile is not connected"))
            }
            return measureLatency(session)
        }
        let current = session.snapshot()
        guard current.state == "disconnected" || current.state == "error" else {
            return (409, err("VPN is not disconnected"))
        }
        let profile: [String: Any]
        let id: Int64
        switch resolveProfile(configId: request.configId, link: request.link,
                              protocol: request.protocol) {
        case .failure(let failure):
            return (failure.status, err(failure.message))
        case .success(let value):
            profile = value.0
            id = value.1
        }
        let started = startTunnel(config: profile, configId: id, temporary: true)
        guard started.0 == 200 else {
            _ = vpnDisconnect()
            return started
        }
        let measured = measureLatency(session)
        _ = vpnDisconnect()
        return measured
    }

    private func measureLatency(_ session: TunnelSession) -> (Int, String) {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<Int, Error>?
        session.measure { outcome in
            result = outcome
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 12) == .success, let outcome = result else {
            return (504, err("tunnel latency probe timed out"))
        }
        switch outcome {
        case .success(let ms):
            return (200, json(["latencyMs": ms]))
        case .failure(let error):
            return (504, err(error.localizedDescription))
        }
    }

    private func saveSelectedConfigId(_ id: Int64) {
        guard id > 0 else { return }
        let shared = UserDefaults(suiteName: APP_GROUP)
        shared?.set(NSNumber(value: id), forKey: "configId")
        shared?.synchronize()
    }

    // ============================================================
    //  VK — свой WKWebView
    // ============================================================

    private func vkLogin() -> (Int, String) {
        if vkLoginInProgress {
            return (200, json(["ok": true, "needsUi": false, "message": "already in progress"]))
        }

        vkLoginInProgress = true
        vkLoginMessage = "Открываю окно авторизации..."
        log("[VK] opening WKWebView")

        DispatchQueue.main.async {
            guard let rootVC = self.topViewController() else {
                self.vkLoginInProgress = false
                self.emitEvent(self.json(["type": "error", "message": "no root view controller"]))
                return
            }

            let vc = VkWebViewController(
                onSuccess: { [weak self] token in
                    guard let self = self else { return }
                    self.vkLoginInProgress = false
                    self.vkLoginMessage = ""
                    self.vkWebVC = nil
                    self.saveVkToken(token)
                    self.log("[VK] token received successfully")
                    self.emitEvent(self.json(["type": "progress",
                                              "kind": "vk_token", "percent": 100]))
                },
                onError: { [weak self] message in
                    guard let self = self else { return }
                    self.vkLoginInProgress = false
                    self.vkLoginMessage = message
                    self.vkWebVC = nil
                    self.log("[VK] error: \(message)")
                    self.emitEvent(self.json(["type": "error", "message": "VK: \(message)"]))
                }
            )

            self.vkWebVC = vc
            rootVC.present(vc, animated: true)
        }

        return (200, json(["ok": true, "needsUi": false]))
    }

    private func topViewController() -> UIViewController? {
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    // ============================================================
    //  VK Calls
    // ============================================================

    private func vkCallsStart(body: String) -> (Int, String) {
        guard let token = readVkToken() else { return (400, err("no VK token")) }
        guard let data = body.data(using: .utf8),
              let b = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (400, err("bad json")) }

        let s = loadSettings()
        let workers = b["workers"] as? Int ?? s["workers"] as? Int ?? DEFAULT_WORKERS
        let aw = b["autoApiWorkers"] as? Int
            ?? s["autoApiWorkers"] as? Int ?? DEFAULT_AUTO_API_WORKERS
        let count = callCountForWorkers(workers: workers, aw: aw)

        var hashes: [String] = []
        var callIds: [String] = []

        for slot in 0..<count {
            if slot > 0 { Thread.sleep(forTimeInterval: count <= 4 ? 0.08 : 0.202) }
            let (cid, hash, errCode) = startVkCall(token: token)
            if !hash.isEmpty {
                hashes.append(hash); callIds.append(cid); activeCallIds.append(cid)
            } else if [4, 5, 27, 28].contains(errCode) {
                return (401, err("VK token invalid"))
            }
        }
        if hashes.isEmpty { return (500, err("no calls created")) }
        return (200, json(["hashes": hashes, "callIds": callIds]))
    }

    private func callCountForWorkers(workers: Int, aw: Int) -> Int {
        let aw2 = aw <= 0 ? DEFAULT_AUTO_API_WORKERS : aw
        let w2 = workers <= 0 ? DEFAULT_WORKERS : workers
        let count = Int(ceil(Double(w2) / Double(aw2)))
        return min(max(count, 1), 6)
    }

    private func finishRovsCalls() {
        let ids = rovsCallIds
        rovsCallIds.removeAll()
        guard let token = readVkToken(), !ids.isEmpty else { return }
        for id in ids {
            guard let url = URL(string: VK_API_BASE + "calls.forceFinish") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var query = URLComponents()
            query.queryItems = [URLQueryItem(name: "call_id", value: id), URLQueryItem(name: "v", value: VK_API_VERSION)]
            req.httpBody = query.percentEncodedQuery?.data(using: .utf8)
            let sem = DispatchSemaphore(value: 0)
            let task = URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }
            task.resume()
            if sem.wait(timeout: .now() + 6) != .success { task.cancel() }
        }
    }

    private func startVkCall(token: String) -> (String, String, Int) {
        guard let url = URL(string: VK_API_BASE + "calls.start") else { return ("", "", -1) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
            "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        req.httpBody = "v=\(VK_API_VERSION)".data(using: .utf8)

        let sem = DispatchSemaphore(value: 0)
        var result: (String, String, Int) = ("", "", -1)

        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            if let e = j["error"] as? [String: Any] {
                result = ("", "", e["error_code"] as? Int ?? 0)
                return
            }
            guard let r = j["response"] as? [String: Any] else { return }
            let callId = r["call_id"] as? String ?? ""
            let okLink = r["ok_join_link"] as? String ?? ""
            let joinLink = r["join_link"] as? String ?? ""
            let hash = !okLink.isEmpty ? okLink
                : (joinLink.components(separatedBy: "/").last ?? "")
            result = (callId, hash, 0)
        }.resume()
        sem.wait()
        return result
    }

    // ============================================================
    //  Helpers
    // ============================================================

    private func json(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    private func jsonString(from obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    private func err(_ message: String) -> String {
        json(["error": message])
    }

    private func queryValue(_ query: String, _ key: String) -> String? {
        for kv in query.split(separator: "&") {
            let parts = kv.split(separator: "=", maxSplits: 1)
            if parts.count == 2 && parts[0] == key { return String(parts[1]) }
        }
        return nil
    }
}
