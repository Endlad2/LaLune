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
    private var mtu: Int = 0
    private let onReady: (Network) -> Void
    private let onPacket: (Data) -> Void
    private let onFailure: () -> Void

    init(link: String, settings: [String: Any], queue: DispatchQueue,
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
        guard fcntl(app, F_SETFL, O_NONBLOCK) != -1,
              fcntl(app, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(peer, F_SETFD, FD_CLOEXEC) != -1,
              let native = link.withCString({ url in
                  json.withCString { lalune_tots_start(url, $0, peer) }
              }) else {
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
        source.resume()
        timer.resume()
    }

    private func poll() {
        guard let handle else { return }
        var network = LaluneTotsNetwork()
        switch lalune_tots_poll(handle, &network) {
        case 0:
            return
        case 1:
            guard mtu == 0 else { return }
            mtu = Int(network.mtu)
            guard (576...1400).contains(mtu) else { fail(); return }
            func address(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> String {
                "\(ip.0).\(ip.1).\(ip.2).\(ip.3)"
            }
            timer?.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
            let count = min(network.route_count, 256)
            let routes = (0..<count).map {
                PacketCodec.ipv4String(lalune_tots_route(&network, $0))
            }
            onReady(Network(tunnelIP: address(network.tunnel_ipv4), routes: routes, mtu: mtu))
        default:
            fail()
        }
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
        if let handle {
            self.handle = nil
            lalune_tots_stop(handle)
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
