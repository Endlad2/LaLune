// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// Data plane for Soar in the NetworkExtension process. Swift owns the
/// packetFlow facing datagram socket; Rust owns a duplicate of its peer.
final class SoarPacketBridge {
    struct SplitRules {
        let allowlist: Bool
        let domains: [String]
        let cidrs: [String]
    }
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var socket: Int32 = -1
    private var stopSocks: (() -> Void)?
    private var tunnel: UnsafeMutableRawPointer?
    private let mtu: Int
    private let onPacket: (Data) -> Void
    private let onFailure: () -> Void

    static func ipv4Resolvers(for config: [String: Any]) throws -> [String] {
        let profile = config["soarConfig"] as? [String: Any] ?? config
        guard let resolvers = profile["resolvers"] as? [String], !resolvers.isEmpty else {
            throw failure("В профиле Soar нет DNS-резолверов")
        }
        return try resolvers.map { resolver in
            let parts = resolver.split(separator: ":", omittingEmptySubsequences: false)
            var address = in_addr()
            guard (1...2).contains(parts.count),
                  String(parts[0]).withCString({ inet_pton(AF_INET, $0, &address) }) == 1,
                  parts.count == 1 || UInt16(parts[1]).map({ $0 != 0 }) == true else {
                throw failure("Для системного туннеля Soar нужны IPv4-адреса DNS-резолверов")
            }
            return String(parts[0])
        }
    }

    /// Call init, send and stop on the provider's serial owner queue.
    convenience init(config: [String: Any], mtu: UInt16, dnsIPv4: UInt32?,
         splitRules: SplitRules?, queue: DispatchQueue,
         onPacket: @escaping (Data) -> Void, onFailure: @escaping () -> Void) throws {
        _ = try Self.ipv4Resolvers(for: config)
        let profile = config["soarConfig"] as? [String: Any] ?? config
        let json = String(decoding: try JSONSerialization.data(withJSONObject: profile), as: UTF8.self)
        let resolver = dnsIPv4 ?? 0x08080808
        let password: String?
        let socksHandle: UnsafeMutableRawPointer?
        if let splitRules {
            // The route-aware listener can open direct egress. A throwaway
            // credential prevents unrelated local clients from using it.
            let credential = UUID().uuidString.lowercased()
            password = credential
            let rules = String(decoding: try JSONSerialization.data(withJSONObject: [
                "allowlist": splitRules.allowlist, "domains": splitRules.domains,
                "cidrs": splitRules.cidrs, "resolver": PacketCodec.ipv4String(resolver),
                "password": credential,
            ]), as: UTF8.self)
            socksHandle = json.withCString { config in
                rules.withCString { lalune_soar_start_routed(config, $0) }
            }
        } else {
            password = nil
            socksHandle = json.withCString { lalune_soar_start($0, 0) }
        }
        guard let socks = socksHandle else {
            throw Self.failure("Не удалось запустить локальный SOCKS5 Soar")
        }
        try self.init(port: lalune_soar_port(socks), mtu: mtu, dnsIPv4: dnsIPv4,
                      password: password, queue: queue, stopSocks: { lalune_soar_stop(socks) },
                      onPacket: onPacket, onFailure: onFailure)
    }

    convenience init(jorey config: [String: Any], mtu: UInt16, queue: DispatchQueue,
                     onPacket: @escaping (Data) -> Void, onFailure: @escaping () -> Void) throws {
        let port: UInt16 = 39178
        let request: [String: Any] = [
            "socks": "127.0.0.1:\(port)", "kcp": "127.0.0.1:0",
            "wss": config["wss"] as Any, "https": config["https"] as Any,
            "tls_name": config["tlsName"] as Any, "seed": config["seed"] as Any,
            "ca_pem": config["caPem"] as Any, "psk": config["psk"] as Any,
            "key_id": config["clientId"] as Any,
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        guard let socks = json.withCString({ jorey_client_start($0) }) else {
            throw Self.failure("Не удалось запустить локальный SOCKS5 Jorey")
        }
        try self.init(port: port, mtu: mtu, dnsIPv4: nil, password: nil, queue: queue,
                      stopSocks: { jorey_client_stop(socks) }, onPacket: onPacket, onFailure: onFailure)
    }

    private init(port: UInt16, mtu: UInt16, dnsIPv4: UInt32?, password: String?,
                 queue: DispatchQueue, stopSocks: @escaping () -> Void,
                 onPacket: @escaping (Data) -> Void, onFailure: @escaping () -> Void) throws {
        self.mtu = Int(mtu)
        self.onPacket = onPacket
        self.onFailure = onFailure
        let resolver = dnsIPv4 ?? 0x08080808
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else {
            stopSocks()
            throw Self.failure("Не удалось создать канал пакетов Soar")
        }
        let app = descriptors[0]
        let peer = descriptors[1]
        defer { close(peer) }
        guard fcntl(app, F_SETFL, O_NONBLOCK) != -1,
              fcntl(app, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(peer, F_SETFD, FD_CLOEXEC) != -1 else {
            close(app)
            stopSocks()
            throw Self.failure("Не удалось настроить канал пакетов Soar")
        }
        let handle: UnsafeMutableRawPointer?
        if let password {
            handle = password.withCString { lalune_soar_tun_start_routed(peer, mtu, port, resolver, $0) }
        } else if let dnsIPv4 {
            handle = lalune_soar_tun_start_with_dns(peer, mtu, port, dnsIPv4)
        } else {
            handle = lalune_soar_tun_start(peer, mtu, port)
        }
        guard let tunnel = handle else {
            close(app)
            stopSocks()
            throw Self.failure("Не удалось запустить обработчик пакетов Soar")
        }
        self.socket = app
        self.stopSocks = stopSocks
        self.tunnel = tunnel
        let source = DispatchSource.makeReadSource(fileDescriptor: app, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { _ = close(app) }
        source.resume()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, let tunnel = self.tunnel, !lalune_soar_tun_running(tunnel) else { return }
            self.fail()
        }
        timer.resume()
    }

    func send(_ packet: Data) {
        guard socket >= 0, !packet.isEmpty, packet.count <= mtu,
              packet.first.map({ $0 >> 4 == 4 }) == true else { return }
        let result = packet.withUnsafeBytes { bytes in
            Darwin.send(socket, bytes.baseAddress, bytes.count, 0)
        }
        if result < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != ENOBUFS && errno != EINTR {
            fail()
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: mtu + 1)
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
            if count <= mtu, buffer[0] >> 4 == 4 { onPacket(Data(buffer.prefix(count))) }
        }
    }

    private func fail() {
        stop()
        onFailure()
    }

    func stop() {
        socket = -1
        source?.cancel()
        source = nil
        timer?.cancel()
        timer = nil
        if let tunnel {
            self.tunnel = nil
            lalune_soar_tun_stop(tunnel)
        }
        if let stopSocks {
            self.stopSocks = nil
            stopSocks()
        }
    }

    deinit { stop() }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "LaLune.SoarPacketBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
