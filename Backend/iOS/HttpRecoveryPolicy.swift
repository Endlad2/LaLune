// SPDX-License-Identifier: Apache-2.0
//
// Foreground-only health probes. All calls are serialized on the main queue.
import Foundation

struct HttpRecoveryPolicy {
    private(set) var active = false
    private var generation: UInt64 = 0
    private var inFlight: UInt64?
    private var failures = 0
    private var lastRecovery: TimeInterval?
    private let cooldown: TimeInterval = 3

    mutating func resume() {
        guard !active else { return }
        active = true
        failures = 0
    }

    mutating func suspend() {
        active = false
        failures = 0
        inFlight = nil
        generation &+= 1
    }

    mutating func beginProbe() -> UInt64? {
        guard active, inFlight == nil else { return nil }
        generation &+= 1
        inFlight = generation
        return generation
    }

    // True means restart only the HTTP listener, never the VPN session.
    mutating func finishProbe(_ ticket: UInt64, healthy: Bool,
                              now: TimeInterval) -> Bool {
        guard active, inFlight == ticket else { return false }
        inFlight = nil
        if healthy {
            failures = 0
            return false
        }
        failures = min(failures + 1, 2)
        guard failures >= 2 else { return false }
        if let lastRecovery, now - lastRecovery < cooldown { return false }
        lastRecovery = now
        failures = 0
        return true
    }
}
