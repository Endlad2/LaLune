// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Writes extension diagnostics into the shared App Group log that the
/// in-process backend exposes through `/logs`. NSLog alone is invisible from
/// the app UI, which made iOS logs look like only "connected/disconnected".
enum TunnelLog {
    private static let queue = DispatchQueue(label: "lalune.tunnel.log")
    private static let lock = NSLock()
    private static let formatter = ISO8601DateFormatter()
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
        guard let url else { return }
        queue.async {
            lock.lock()
            defer { lock.unlock() }
            let timestamp = formatter.string(from: Date())
            guard let data = "[\(timestamp)] \(clean)\n".data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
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
