// SPDX-License-Identifier: Apache-2.0
//
// Ядра CSQTT / CSQTTR / RoVS (iOS). Скачивание + парсинг логов +
// запись общих настроек для Tunnel Extension.

import Foundation

@available(iOS 16.7, *)
final class CoreManager {

    static let shared = CoreManager()

    private let APP_GROUP = "group.com.lalune"
    private let EMBEDDED_CSQTT_VERSION = "2.5.1"
    private let EMBEDDED_CSQTTR_VERSION = "2.5.2"
    private let EMBEDDED_ROVS_VERSION = "2.5.2"

    private let LATEST_CSQTT_URL =
        "https://raw.githubusercontent.com/Endlad2/csqtt-core/refs/heads/main/LATEST"
    private let LATEST_CSQTTR_URL =
        "https://raw.githubusercontent.com/Endlad2/csqttr-core/refs/heads/main/LATEST"
    private let LATEST_ROVS_URL =
        "https://raw.githubusercontent.com/Endlad2/RoVS/refs/heads/main/LATEST"
    private let CSQTTR_URL_TEMPLATE =
        "https://github.com/Endlad2/csqttr-core/releases/download/%@/%@"
    private let ROVS_URL_TEMPLATE =
        "https://github.com/Endlad2/RoVS/releases/download/%@/%@"

    private let CSQTT_URL_TEMPLATE =
        "https://github.com/Endlad2/csqtt-core/releases/download/%@/%@"

    private let PROXY_URL = "http://31.77.148.203:8855/?url="
    private let UA_BROWSER =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    private let UA_CURL = "curl/7.68.0"

    private let tunconfRe = try! NSRegularExpression(pattern: "TUNCONF:([\\d.]+):([\\d.,]+)")
    private let tunconfAltRe = try! NSRegularExpression(pattern: "Tunnel IP:\\s*([\\d.]+)(?:/\\d+)?\\s*\\|\\s*DNS:\\s*([\\d.,]+)")
    private let statsRe = try! NSRegularExpression(pattern: "\\[СТАТИСТИКА\\]\\s*Активных:\\s*(\\d+)\\s*\\|\\s*Трафи[кф]+:\\s*([\\d.]+)")

    private var appDir: URL {
        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: APP_GROUP) {
            let dir = container.appendingPathComponent("la-lune", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("la-lune", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var coreDir: URL { appDir.appendingPathComponent("core", isDirectory: true) }

    // MARK: - Чтение локальной версии

    func readLatest(protocol proto: String = "CSQTT") -> String {
        let upper = proto.uppercased()
        if upper.hasPrefix("ROVS") { return EMBEDDED_ROVS_VERSION }
        if upper.hasPrefix("CSQTTR") { return EMBEDDED_CSQTTR_VERSION }
        if upper.hasPrefix("CSQTT") { return EMBEDDED_CSQTT_VERSION }

        let f = latestFile(protocol: proto)
        return (try? String(contentsOf: f, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func latestFile(protocol proto: String) -> URL {
        let upper = proto.uppercased()
        let name: String
        if upper.hasPrefix("ROVS") {
            name = "LATEST.ROVS"
        } else if upper.hasPrefix("CSQTTR") {
            name = "LATEST.CSQTTR"
        } else {
            name = "LATEST.Csqtt"
        }
        return appDir.appendingPathComponent(name)
    }

    func corePath(protocol proto: String = "CSQTT") -> String? {
        let upper = proto.uppercased()
        if upper.hasPrefix("ROVS") {
            return "embedded://rovs/\(EMBEDDED_ROVS_VERSION)"
        }
        if upper.hasPrefix("CSQTTR") {
            return "embedded://csqttr/\(EMBEDDED_CSQTTR_VERSION)"
        }
        if upper.hasPrefix("CSQTT") {
            return "embedded://csqtt/\(EMBEDDED_CSQTT_VERSION)"
        }
        return nil
    }

    // MARK: - LATEST

    func fetchLatestVersion(protocol proto: String = "CSQTT") -> String? {
        let upper = proto.uppercased()
        let baseURL: String
        if upper.hasPrefix("ROVS") {
            baseURL = LATEST_ROVS_URL
        } else if upper.hasPrefix("CSQTTR") {
            baseURL = LATEST_CSQTTR_URL
        } else {
            baseURL = LATEST_CSQTT_URL
        }
        for level in 1...3 {
            let urlStr = level == 1
                ? baseURL
                : PROXY_URL + (baseURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            req.setValue(level == 3 ? UA_CURL : UA_BROWSER, forHTTPHeaderField: "User-Agent")

            let sem = DispatchSemaphore(value: 0)
            var result: String?
            URLSession.shared.dataTask(with: req) { data, _, _ in
                defer { sem.signal() }
                guard let data = data, let s = String(data: data, encoding: .utf8) else { return }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty
                    && !trimmed.contains("Server error")
                    && !trimmed.contains("No connection adapters")
                    && !trimmed.contains("curl error") {
                    result = trimmed
                }
            }.resume()
            sem.wait()
            if let r = result { return r }
        }
        return nil
    }

    // MARK: - Download

    func downloadCore(protocol proto: String = "CSQTT") -> Bool {
        let upper = proto.uppercased()
        // CSQTT, CSQTTR and RoVS are embedded into LaLuneTunnel.appex at build
        // time. iOS must not download/execute replacement core binaries at runtime.
        return upper.hasPrefix("CSQTT") || upper.hasPrefix("CSQTTR") || upper.hasPrefix("ROVS")
    }

    private func downloadCsqtt() -> Bool {
        guard let version = fetchLatestVersion(protocol: "CSQTT") else { return false }
        let filename = "csqtt-core"
        let base = String(format: CSQTT_URL_TEMPLATE, version, filename)
        return downloadFrom(baseURL: base, destName: filename, latestName: "LATEST.Csqtt", latestValue: version)
    }

    private func downloadCsqttr() -> Bool {
        guard let version = fetchLatestVersion(protocol: "CSQTTR") else { return false }
        let filename = "libcsqttr_ios_core.a"
        let base = String(format: CSQTTR_URL_TEMPLATE, version, filename)
        return downloadFrom(baseURL: base, destName: filename, latestName: "LATEST.CSQTTR", latestValue: version)
    }

    private func downloadRovs() -> Bool {
        guard let version = fetchLatestVersion(protocol: "RoVS") else { return false }
        let filename = "librovs_ios_core.a"
        let base = String(format: ROVS_URL_TEMPLATE, version, filename)
        return downloadFrom(baseURL: base, destName: filename, latestName: "LATEST.ROVS", latestValue: version)
    }

    private func downloadFrom(baseURL: String, destName: String, latestName: String, latestValue: String) -> Bool {
        for level in 1...3 {
            let urlStr = level == 1
                ? baseURL
                : PROXY_URL + (baseURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 60
            req.setValue(level == 3 ? UA_CURL : UA_BROWSER, forHTTPHeaderField: "User-Agent")

            let sem = DispatchSemaphore(value: 0)
            var success = false
            URLSession.shared.dataTask(with: req) { data, _, _ in
                defer { sem.signal() }
                guard let data = data, data.count > 1024 else { return }
                try? FileManager.default.createDirectory(at: self.coreDir, withIntermediateDirectories: true)
                let dest = self.coreDir.appendingPathComponent(destName)
                try? data.write(to: dest)
                try? latestValue.write(to: self.appDir.appendingPathComponent(latestName),
                                       atomically: true, encoding: .utf8)
                success = true
            }.resume()
            sem.wait()
            if success { return true }
        }
        return false
    }

    // MARK: - Парсинг логов

    func parseTunconf(_ line: String) -> (String, String)? {
        for re in [tunconfRe, tunconfAltRe] {
            let range = NSRange(line.startIndex..., in: line)
            if let m = re.firstMatch(in: line, range: range), m.numberOfRanges >= 3,
               let r1 = Range(m.range(at: 1), in: line),
               let r2 = Range(m.range(at: 2), in: line) {
                return (String(line[r1]), String(line[r2]))
            }
        }
        return nil
    }

    func parseStats(_ line: String) -> (Int, Double)? {
        let range = NSRange(line.startIndex..., in: line)
        if let m = statsRe.firstMatch(in: line, range: range), m.numberOfRanges >= 3,
           let r1 = Range(m.range(at: 1), in: line),
           let r2 = Range(m.range(at: 2), in: line) {
            return (Int(line[r1]) ?? 0, Double(line[r2]) ?? 0.0)
        }
        return nil
    }

    // MARK: - Shared settings для Tunnel

    func tunnelSettings(
        from settingsJson: [String: Any],
        protocol proto: String,
        peer: String,
        password: String,
        hashes: String,
        configId: Int64
    ) -> [String: NSObject] {
        [
            "protocol": proto as NSString,
            "peer": peer as NSString,
            "password": password as NSString,
            "hashes": hashes as NSString,
            "configId": NSNumber(value: configId),
            "workers": NSNumber(value: settingsJson["workers"] as? Int ?? 9),
            "obfs": (settingsJson["obfs"] as? String ?? "video") as NSString,
            "fingerprint": (settingsJson["fingerprint"] as? String ?? "firefox") as NSString,
            "clientIds": (settingsJson["clientIds"] as? String ?? "8202606,6287487") as NSString,
            "vkAuthMode": (settingsJson["vkAuthMode"] as? String ?? "vkcalls") as NSString,
            "authMode": (settingsJson["authMode"] as? String ?? "manual") as NSString,
            "captchaMode": (settingsJson["captchaMode"] as? String ?? "auto") as NSString,
            "turnTransport": (settingsJson["turnTransport"] as? String ?? "udp") as NSString,
            "validateVkHashes": NSNumber(value: settingsJson["validateVkHashes"] as? Bool ?? false),
            "deviceId": (settingsJson["deviceId"] as? String ?? "") as NSString,
        ]
    }

    func writeSharedSettings(_ settings: [String: NSObject]) {
        let shared = UserDefaults(suiteName: APP_GROUP)
        for (key, value) in settings { shared?.set(value, forKey: key) }
        shared?.synchronize()
    }
}
