// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// Packet-flow adapter for ToTS transport workers. All methods and
/// callbacks belong to the PacketTunnelProvider serial queue.
final class TotsPacketBridge {
    struct Network {
        let tunnelIP: String
        let routes: [String]
        let mtu: Int
    }

    private var socket: Int32 = -1
    private var handle: OpaquePointer?
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var logTimer: DispatchSourceTimer?
    private var mtu: Int = 0
    private var lastRoutes: [String] = []
    private var hasNetwork = false
    private let onReady: (Network) -> Void
    private let onPacket: (Data) -> Void
    private let onFailure: () -> Void

    init(link: String, settings: [String: Any], packetKey: Data, queue: DispatchQueue,
         onReady: @escaping (Network) -> Void, onPacket: @escaping (Data) -> Void,
         onFailure: @escaping () -> Void) throws {
        self.onReady = onReady
        self.onPacket = onPacket
        self.onFailure = onFailure
        guard link.utf8.count <= 196 * 1024, !link.utf8.contains(0) else { throw Self.failure }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else { throw Self.failure }
        let app = descriptors[0]
        let peer = descriptors[1]
        defer { close(peer) }
        let keyBytes = [UInt8](packetKey)
        guard keyBytes.count == 32 else { throw Self.failure }
        let native = keyBytes.withUnsafeBufferPointer { key -> OpaquePointer? in
            guard let base = key.baseAddress else { return nil }
            return link.withCString { url in
                json.withCString {
                    lalune_tots_start_with_key(url, $0, peer, base)
                }
            }
        }
        guard fcntl(app, F_SETFL, O_NONBLOCK) != -1,
              fcntl(app, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(peer, F_SETFD, FD_CLOEXEC) != -1,
              let native else {
            close(app)
            throw Self.failure
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: app, queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.socket = app
        self.handle = native
        self.source = source
        self.timer = timer
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { _ = close(app) }
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.poll() }
        let logTimer = DispatchSource.makeTimerSource(queue: queue)
        logTimer.schedule(deadline: .now(), repeating: .milliseconds(500))
        logTimer.setEventHandler { [weak self] in self?.flushLogs() }
        self.logTimer = logTimer
        source.resume()
        timer.resume()
        logTimer.resume()
    }

    private func poll() {
        guard let handle else { return }
        var network = LaluneTotsNetwork()
        switch lalune_tots_poll(handle, &network) {
        case 0:
            return
        case 1:
            func address(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> String {
                "\(ip.0).\(ip.1).\(ip.2).\(ip.3)"
            }
            let count = min(network.route_count, 256)
            let routes = (0..<count).map {
                PacketCodec.ipv4String(lalune_tots_route(&network, $0))
            }
            if !hasNetwork {
                let value = Int(network.mtu)
                guard (576...1400).contains(value) else { fail(); return }
                mtu = value
                hasNetwork = true
                lastRoutes = routes
                // Keep polling so route updates from the worker pool reach
                // the NetworkExtension while the TUN stays up.
                timer?.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
                onReady(Network(tunnelIP: address(network.tunnel_ipv4), routes: routes, mtu: mtu))
            } else if routes != lastRoutes {
                lastRoutes = routes
                onReady(Network(tunnelIP: address(network.tunnel_ipv4), routes: routes, mtu: mtu))
            }
        default:
            fail()
        }
    }

    /// Synchronous initial network record used before the worker pool has
    /// reported any healthy transport. Mirrors the Android order where the
    /// VpnService TUN exists before ToTS workers finish bootstrapping.
    static func inspect(link: String, settings: [String: Any]) -> Network? {
        guard let data = try? JSONSerialization.data(withJSONObject: settings),
              let json = String(data: data, encoding: .utf8) else { return nil }
        var network = LaluneTotsNetwork()
        let status = link.withCString { uri in
            json.withCString { lalune_tots_inspect(uri, $0, &network) }
        }
        guard status == 0, network.mtu >= 576, network.mtu <= 1400 else { return nil }
        func address(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> String {
            "\(ip.0).\(ip.1).\(ip.2).\(ip.3)"
        }
        return Network(tunnelIP: address(network.tunnel_ipv4), routes: [], mtu: Int(network.mtu))
    }

    func send(_ packet: Data) {
        guard socket >= 0, packet.count >= 20, packet.count <= mtu,
              packet.first.map({ $0 >> 4 == 4 }) == true else { return }
        let result = packet.withUnsafeBytes { bytes in
            Darwin.send(socket, bytes.baseAddress, bytes.count, 0)
        }
        if result < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != ENOBUFS && errno != EINTR {
            fail()
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 1401)
        for _ in 0..<32 {
            guard socket >= 0 else { return }
            let count = buffer.withUnsafeMutableBytes { bytes in
                recv(socket, bytes.baseAddress, bytes.count, 0)
            }
            if count < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { fail() }
                return
            }
            guard count > 0 else { return }
            if count >= 20, count <= mtu, buffer[0] >> 4 == 4 { onPacket(Data(buffer.prefix(count))) }
        }
    }

    func stop() {
        socket = -1
        source?.cancel()
        source = nil
        timer?.cancel()
        timer = nil
        logTimer?.cancel()
        logTimer = nil
        flushLogs()
        if let handle {
            self.handle = nil
            lalune_tots_stop(handle)
        }
    }

    /// The ToTS Rust workers emit `tracing` events. Pull them into the shared
    /// NetworkExtension log so the in-app Logs page can show why a provider
    /// or the worker pool could not establish a route.
    private func flushLogs() {
        guard let raw = lalune_tots_take_logs() else { return }
        defer { lalune_tots_logs_free(raw) }
        let text = String(cString: raw)
        for line in text.split(whereSeparator: \.isNewline) {
            TunnelLog.observeTots(String(line))
            TunnelLog.write("[ToTS] \(TunnelLog.redact(String(line)))")
        }
    }

    static func dumpLogs() {
        guard let raw = lalune_tots_take_logs() else { return }
        defer { lalune_tots_logs_free(raw) }
        let text = String(cString: raw)
        for line in text.split(whereSeparator: \.isNewline) {
            TunnelLog.observeTots(String(line))
            TunnelLog.write("[ToTS] \(TunnelLog.redact(String(line)))")
        }
    }

    private func fail() {
        stop()
        onFailure()
    }

    deinit { stop() }

    private static let failure = NSError(domain: "LaLune.TotsPacketBridge", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Не удалось запустить ToTS через собственный TURN"])
}
