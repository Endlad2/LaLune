// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Writes extension diagnostics into the shared App Group log that the
/// in-process backend exposes through `/logs`. NSLog alone is invisible from
/// the app UI, which made iOS logs look like only "connected/disconnected".
enum TunnelLog {
    private static let queue = DispatchQueue(label: "lalune.tunnel.log")
    private static let lock = NSLock()
    private static let formatter = ISO8601DateFormatter()
    // The signed extension may not have the App Group capability, so the file
    // below can be unavailable. Keep the same diagnostics in memory and let
    // the app pull them through NETunnelProviderSession messages.
    private static var buffer: [String] = []
    private static var totsWorkers: [String: Int] = [:]
    private static let totsWorkerPattern = try! NSRegularExpression(
        pattern: #"\b(workers(?:_[a-z_]+)?)=(\d+)\b"#
    )
    private static let url: URL? = {
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.dev.lalune") else {
            return nil
        }
        let directory = container.appendingPathComponent("la-lune", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("tunnel.log")
    }()

    static func write(_ line: String) {
        let clean = line
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: " ")
        NSLog("[LaLuneTunnel] %@", String(clean.prefix(600)))
        let timestamp = formatter.string(from: Date())
        let entry = "[\(timestamp)] \(clean)"
        lock.lock()
        buffer.append(entry)
        if buffer.count > 1024 { buffer.removeFirst(buffer.count - 1024) }
        lock.unlock()
        guard let url else { return }
        queue.async {
            lock.lock()
            defer { lock.unlock() }
            guard let data = "\(entry)\n".data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    static func take() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let lines = buffer
        buffer.removeAll(keepingCapacity: true)
        return lines
    }

    /// Parse ToTS worker counters from the raw worker status line. Parsing
    /// happens before TunnelLog.redact() truncates the diagnostic line.
    static func observeTots(_ line: String) {
        guard line.contains("ToTS status") || line.contains("workers_target=") else { return }
        let text = line as NSString
        let matches = totsWorkerPattern.matches(
            in: line,
            range: NSRange(location: 0, length: text.length)
        )
        var parsed: [String: Int] = [:]
        for match in matches where match.numberOfRanges == 3 {
            let key = text.substring(with: match.range(at: 1))
            if let value = Int(text.substring(with: match.range(at: 2))) {
                parsed[key] = value
            }
        }
        guard !parsed.isEmpty else { return }
        lock.lock()
        for (key, value) in parsed { totsWorkers[key] = value }
        lock.unlock()
    }

    static func totsWorkerSnapshot() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return totsWorkers
    }

    static func resetTotsWorkers() {
        lock.lock()
        totsWorkers.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Core lines may contain credentials. Keep a useful diagnostic line while
    /// removing obvious secret values before it reaches the shared log.
    static func redact(_ line: String) -> String {
        let patterns: [(String, String)] = [
            ("(?i)(password|token|secret|hash|hashes|authorization|auth|key|uri|link)\\s*[:=]\\s*\\S+", "$1 [redacted]"),
            ("(?i)(tots|csqtt|csqttr|rovs|jorey|mrtt)://\\S+", "[redacted]"),
            ("(?i)Bearer\\s+\\S+", "[redacted]"),
        ]
        var result = line
        for (pattern, template) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result, range: range, withTemplate: template
            )
        }
        return String(result.prefix(400))
    }
}
