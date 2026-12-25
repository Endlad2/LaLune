// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    fileprivate enum Failure: LocalizedError {
        case configuration, unsupported, busy, timeout, bridge, core(Int32)
        var errorDescription: String? {
            switch self {
            case .configuration: return "Invalid tunnel configuration."
            case .unsupported: return "This protocol or routing mode is not supported by the native iOS tunnel."
            case .busy: return "The previous tunnel is still stopping."
            case .timeout: return "The core did not provide tunnel network settings in time."
            case .bridge: return "The packet bridge stopped."
            case .core(let code): return "The native tunnel core stopped (code \(code))."
            }
        }
    }

    private let queue = DispatchQueue(label: "com.lalune.packet-tunnel.state")
    private let coreQueue = DispatchQueue(label: "com.lalune.packet-tunnel.core", qos: .userInitiated)
    private let stopQueue = DispatchQueue(label: "com.lalune.packet-tunnel.stop", qos: .userInitiated)
    private var core: NativeCore?
    private var stopRequested = false
    private var stopInFlight = false
    private var hasCoreExited = false
    private var runID: UUID?
    private var bridge: PacketPump?
    private var soarBridge: SoarPacketBridge?
    private var totsBridge: TotsPacketBridge?
    private var pendingStart: ((Error?) -> Void)?
    private var isConnected = false
    private var startDeadline: DispatchWorkItem?
    private var configID: Int64 = 0
    private var protocolName = ""
    private var tunnelIP = ""
    private var rxBytes: UInt64 = 0
    private var txBytes: UInt64 = 0
    private static let port: UInt16 = 52230

    // There is one retained core per extension process; the existing C callback
    // ABI does not carry context. Hold the lock only while copying the target.
    private static let callbackLock = NSLock()
    private static weak var callbackOwner: PacketTunnelProvider?

    private static func setCallbackOwner(_ owner: PacketTunnelProvider?) {
        callbackLock.lock()
        callbackOwner = owner
        callbackLock.unlock()
    }

    private static let coreLog: csqtt_log_callback = { pointer in
        guard let pointer else { return }
        PacketTunnelProvider.callbackLock.lock()
        let owner = PacketTunnelProvider.callbackOwner
        PacketTunnelProvider.callbackLock.unlock()
        guard let owner else { return }
        // Logs are local to the device, but core output can contain
        // credentials; redact them before writing to the shared tunnel log.
        let line = String(cString: pointer)
        TunnelLog.write("[CORE] \(TunnelLog.redact(line))")
        // Only a validated TUNCONF record is allowed to drive tunnel setup.
        guard line.contains("TUNCONF:") || line.localizedCaseInsensitiveContains("Tunnel IP:") else { return }
        owner.queue.async { owner.receiveConfig(line) }
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            guard self.runID == nil else { completionHandler(Failure.busy); return }
            // Never place connection credentials in protocolConfiguration/providerConfiguration.
            guard let request = options?["request"] as? Data, request.count <= 256 * 1024,
                  let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any],
                  let config = object["config"] as? [String: Any],
                  let settings = object["settings"] as? [String: Any] else {
                completionHandler(Failure.configuration)
                return
            }
            let kind = (config["protocol"] as? String) ?? (settings["protocol"] as? String) ?? ""
            TunnelLog.write("[VPN] start protocol=\(kind) configId=\(object["configId"] ?? "?")")
            if kind.caseInsensitiveCompare("ToTS") == .orderedSame {
                self.startTots(config, settings, object, completionHandler)
                return
            }
            if kind.caseInsensitiveCompare("Jorey") == .orderedSame {
                self.startJorey(config, settings, object, completionHandler)
                return
            }
            if kind.caseInsensitiveCompare("Soar") == .orderedSame {
                self.startSoar(config, settings, object, completionHandler)
                return
            }
            do {
                let core = try NativeCore(config: config, settings: settings)
                let id = UUID()
                self.core = core
                self.stopRequested = false
                self.stopInFlight = false
                self.hasCoreExited = false
                self.runID = id
                self.configID = (object["configId"] as? NSNumber)?.int64Value ?? 0
                self.protocolName = core.name
                self.pendingStart = completionHandler
                self.tunnelIP = ""
                self.rxBytes = 0
                self.txBytes = 0
                Self.setCallbackOwner(self)
                core.install(Self.coreLog)

                let deadline = DispatchWorkItem { [weak self] in
                    guard let self, self.runID == id, self.pendingStart != nil else { return }
                    self.fail(Failure.timeout, id)
                }
                self.startDeadline = deadline
                self.queue.asyncAfter(deadline: .now() + .seconds(45), execute: deadline)
                self.coreQueue.async {
                    let result = core.run(listen: "127.0.0.1:\(Self.port)")
                    self.queue.async { self.coreExited(result, id) }
                }
            } catch {
                TunnelLog.write("[VPN] start error: \(error.localizedDescription)")
                completionHandler(error)
            }
        }
    }

    private func receiveConfig(_ line: String) {
        guard pendingStart != nil, bridge == nil, let id = runID, let core else { return }
        let pattern = #"(?i)(?:TUNCONF:([0-9.]+):([0-9.,]+)|Tunnel IP:\s*([0-9.]+)(?:/[0-9]+)?\s*\|\s*DNS:\s*([0-9.,]+))"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
        else { return }
        func value(_ index: Int) -> String? { Range(match.range(at: index), in: line).map { String(line[$0]) } }
        guard let ip = value(1) ?? value(3), Ipv4Routing.parseIPv4Literal(ip) != nil else { return }
        let dns = (value(2) ?? value(4) ?? "").split(separator: ",").map(String.init)
            .filter { Ipv4Routing.parseIPv4Literal($0) != nil }
        let resolvers = core.dnsAddress.map { [$0] } ?? (dns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : Array(dns.prefix(4)))
        tunnelIP = ip
        TunnelLog.write("[VPN] core TUNCONF ip=\(ip) dns=\(dns.joined(separator: ","))")

        let bridge = PacketPump(host: "127.0.0.1", port: Self.port)
        self.bridge = bridge
        bridge.onDatagram = { [weak self] packet in
            self?.queue.async { [weak self] in
                guard let self, self.runID == id, self.isConnected, Self.validIPv4(packet) else { return }
                if self.packetFlow.writePackets([Data(packet)], withProtocols: [NSNumber(value: AF_INET)]) {
                    self.rxBytes &+= UInt64(packet.count)
                }
            }
        }
        bridge.onStateChange = { [weak self] ready, message in
            guard !ready, message != nil else { return }
            self?.queue.async { [weak self] in self?.fail(Failure.bridge, id) }
        }
        guard bridge.start() else { fail(Failure.bridge, id); return }

        applyNetwork(id: id, ip: ip, resolvers: resolvers, routing: core.routing,
                     additionalRoutes: [], mtu: core.name == "RoVS" ? 1040 : 1280,
                     captureDomainRoutes: core.routing.coreClassifiesAllowlist)
    }

    private func startTots(_ profile: [String: Any], _ settings: [String: Any], _ request: [String: Any],
                           _ completion: @escaping (Error?) -> Void) {
        TunnelLog.resetTotsWorkers()
        guard let link = profile["totsLink"] as? String else {
            completion(Failure.configuration)
            return
        }
        guard let encodedKey = profile["totsPacketKey"] as? String,
              let packetKey = Data(base64Encoded: encodedKey),
              packetKey.count == 32 else {
            TunnelLog.write("[ToTS] packet key is missing from the app handoff")
            completion(Failure.configuration)
            return
        }
        // Binding files live in the shared App Group so the app writes them and
        // this extension reads them: Rawline profile parts (MAX token/device/group,
        // VK token, WB Chat session) and the MAX TURN file written by the bridge.
        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.dev.lalune") {
            let directory = container.appendingPathComponent("la-lune", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            setenv("TOTS_MAX_BINDING", directory.appendingPathComponent("max-binding.json").path, 1)
            setenv("TOTS_MAX_TURN_FILE", directory.appendingPathComponent("max-turn.json").path, 1)
            setenv("TOTS_WB_CHAT_SESSION_FILE", directory.appendingPathComponent("session.wb-session").path, 1)
        }
        let initialRouting = Ipv4Routing.profile(settings: settings, requiredIPs: [], includeServices: false)
        guard NativeCore.supports(initialRouting) else { completion(Failure.unsupported); return }
        let resolvers: [String]
        if let configured = settings["profileDnsIPv4"] {
            guard let ip = configured as? String, Ipv4Routing.parseIPv4Literal(ip) != nil else {
                completion(Failure.configuration)
                return
            }
            resolvers = [ip]
        } else {
            resolvers = ["1.1.1.1", "8.8.8.8"]
        }
        let id = UUID()
        do {
            // Apply the TUN settings before starting the worker pool. On
            // Android the VpnService interface already exists when ToTS
            // reports its descriptor; waiting for worker route readiness on
            // iOS left the extension without a TUN and the system cancelled
            // the tunnel. Worker routes are refreshed below once known.
            guard let initial = TotsPacketBridge.inspect(link: link, settings: settings) else {
                TunnelLog.write("[ToTS] link inspection failed")
                TotsPacketBridge.dumpLogs()
                completion(Failure.configuration)
                return
            }
            TunnelLog.write("[ToTS] applying initial TUN ip=\(initial.tunnelIP) mtu=\(initial.mtu)")
            let bridge = try TotsPacketBridge(link: link, settings: settings, packetKey: packetKey,
                                              queue: queue, onReady: { [weak self] network in
                guard let self, self.runID == id else { return }
                // The empty-route record is the immediate startup network
                // already applied above. Only update NetworkExtension when
                // the worker pool discovers actual transport endpoints.
                guard !network.routes.isEmpty else { return }
                TunnelLog.write("[ToTS] route update count=\(network.routes.count)")
                let routing = Ipv4Routing.profile(settings: settings, requiredIPs: network.routes.map { "\($0)/32" },
                                                  includeServices: false)
                guard Set(resolvers).isDisjoint(with: network.routes), NativeCore.supports(routing) else {
                    self.fail(Failure.configuration, id)
                    return
                }
                self.tunnelIP = network.tunnelIP
                self.applyNetwork(id: id, ip: network.tunnelIP, resolvers: resolvers, routing: routing,
                                  additionalRoutes: [], mtu: Int(network.mtu))
            }, onPacket: { [weak self] packet in
                guard let self, self.runID == id, self.isConnected, Self.validIPv4([UInt8](packet)) else { return }
                if self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)]) {
                    self.rxBytes &+= UInt64(packet.count)
                }
            }, onFailure: { [weak self] in self?.fail(Failure.bridge, id) })
            self.totsBridge = bridge
            self.runID = id
            self.configID = (request["configId"] as? NSNumber)?.int64Value ?? 0
            self.protocolName = "ToTS"
            self.tunnelIP = initial.tunnelIP
            self.rxBytes = 0
            self.txBytes = 0
            self.pendingStart = completion
            let deadline = DispatchWorkItem { [weak self] in self?.fail(Failure.timeout, id) }
            self.startDeadline = deadline
            queue.asyncAfter(deadline: .now() + .seconds(45), execute: deadline)
            applyNetwork(id: id, ip: initial.tunnelIP, resolvers: resolvers,
                         routing: initialRouting, additionalRoutes: [], mtu: initial.mtu)
        } catch {
            TunnelLog.write("[ToTS] start error: \(error.localizedDescription)")
            TotsPacketBridge.dumpLogs()
            completion(error)
        }
    }

    private func startJorey(_ profile: [String: Any], _ settings: [String: Any], _ request: [String: Any],
                            _ completion: @escaping (Error?) -> Void) {
        guard let config = profile["joreyConfig"] as? [String: Any] else {
            completion(Failure.configuration)
            return
        }
        let endpoints = ["wss", "https"].compactMap { key -> String? in
            guard let endpoint = config[key] as? String,
                  let host = URLComponents(string: "lalune://\(endpoint)")?.host,
                  Ipv4Routing.parseIPv4Literal(host) != nil else { return nil }
            return "\(host)/32"
        }
        let routing = Ipv4Routing.profile(settings: settings, requiredIPs: endpoints, includeServices: false)
        guard NativeCore.supports(routing) else { completion(Failure.unsupported); return }
        let id = UUID()
        let ip = "10.66.67.12"
        let mtu: UInt16 = 1280
        do {
            let bridge = try SoarPacketBridge(jorey: config, mtu: mtu, queue: queue, onPacket: { [weak self] packet in
                guard let self, self.runID == id, self.isConnected, Self.validIPv4([UInt8](packet)) else { return }
                if self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)]) {
                    self.rxBytes &+= UInt64(packet.count)
                }
            }, onFailure: { [weak self] in self?.fail(Failure.bridge, id) })
            self.soarBridge = bridge
            self.runID = id
            self.configID = (request["configId"] as? NSNumber)?.int64Value ?? 0
            self.protocolName = "Jorey"
            self.tunnelIP = ip
            self.rxBytes = 0
            self.txBytes = 0
            self.pendingStart = completion
            let deadline = DispatchWorkItem { [weak self] in self?.fail(Failure.timeout, id) }
            self.startDeadline = deadline
            queue.asyncAfter(deadline: .now() + .seconds(45), execute: deadline)
            applyNetwork(id: id, ip: ip, resolvers: ["198.18.0.1"], routing: routing,
                         additionalRoutes: ["198.18.0.0/15"], mtu: Int(mtu))
        } catch { completion(error) }
    }

    private func startSoar(_ profile: [String: Any], _ settings: [String: Any], _ request: [String: Any],
                           _ completion: @escaping (Error?) -> Void) {
        guard let config = profile["soarConfig"] as? [String: Any] else {
            completion(Failure.configuration)
            return
        }
        let resolverIPs: [String]
        do { resolverIPs = try SoarPacketBridge.ipv4Resolvers(for: config) }
        catch { completion(error); return }
        // 198.18/15 is used by tun2proxy virtual DNS and synthetic answers.
        // An upstream resolver in that range cannot be reached unambiguously.
        guard resolverIPs.allSatisfy({ address in
            guard let ip = Ipv4Routing.parseIPv4Literal(address) else { return false }
            return ip & 0xFFFE0000 != 0xC6120000
        }) else { completion(Failure.configuration); return }
        let controlRoutes = resolverIPs.map { "\($0)/32" }
        let profileRouting = Ipv4Routing.profile(settings: settings, requiredIPs: controlRoutes,
                                                 includeServices: false)
        // Let iOS bypass only LAN and the actual transport resolvers. User
        // rules are evaluated against the actual host/address in the bridge,
        // never against a shared synthetic address.
        let routing = Ipv4Routing.profile(settings: [:], requiredIPs: controlRoutes,
                                          includeServices: false)
        let cidrs = profileRouting.whitelist ? profileRouting.proxyCidrs
            : profileRouting.bypassCidrs.filter { !routing.bypassCidrs.contains($0) }
        let domains = profileRouting.coreDomainRules
        let hasSplitRules = !domains.isEmpty || !cidrs.isEmpty
        guard (!profileRouting.whitelist || hasSplitRules), domains.count <= 256, cidrs.count <= 256 else {
            completion(Failure.unsupported)
            return
        }
        let splitRules = hasSplitRules ? SoarPacketBridge.SplitRules(
            allowlist: profileRouting.whitelist, domains: domains, cidrs: cidrs
        ) : nil
        let dnsIPv4: UInt32?
        if let configured = settings["profileDnsIPv4"] {
            guard let text = configured as? String, let value = Ipv4Routing.parseIPv4Literal(text),
                  value >> 24 != 0, value >> 24 != 127, value >> 24 < 224,
                  value & 0xFFFE0000 != 0xC6120000 else {
                completion(Failure.configuration)
                return
            }
            dnsIPv4 = value
        } else {
            dnsIPv4 = nil
        }
        let id = UUID()
        let ip = "10.66.67.12"
        let mtu: UInt16 = 1280
        do {
            let bridge = try SoarPacketBridge(config: config, mtu: mtu, dnsIPv4: dnsIPv4,
                                              splitRules: splitRules, queue: queue, onPacket: { [weak self] packet in
                guard let self, self.runID == id, self.isConnected, Self.validIPv4([UInt8](packet)) else { return }
                if self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)]) {
                    self.rxBytes &+= UInt64(packet.count)
                }
            }, onFailure: { [weak self] in self?.fail(Failure.bridge, id) })
            self.soarBridge = bridge
            self.runID = id
            self.configID = (request["configId"] as? NSNumber)?.int64Value ?? 0
            self.protocolName = "Soar"
            self.tunnelIP = ip
            self.rxBytes = 0
            self.txBytes = 0
            self.pendingStart = completion
            let deadline = DispatchWorkItem { [weak self] in self?.fail(Failure.timeout, id) }
            self.startDeadline = deadline
            queue.asyncAfter(deadline: .now() + .seconds(45), execute: deadline)
            let virtualDNS = splitRules != nil || dnsIPv4 == nil
            let dns = virtualDNS ? "198.18.0.1" : (dnsIPv4.map(PacketCodec.ipv4String) ?? "198.18.0.1")
            applyNetwork(id: id, ip: ip, resolvers: [dns], routing: routing,
                         additionalRoutes: virtualDNS ? ["198.18.0.0/15"] : [], mtu: Int(mtu))
        } catch { completion(error) }
    }

    private func applyNetwork(id: UUID, ip: String, resolvers: [String], routing: Ipv4Routing,
                              additionalRoutes: [String], mtu: Int,
                              captureDomainRoutes: Bool = false) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: [ip], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = routing.whitelist && !captureDomainRoutes
            ? (routing.proxyCidrs + additionalRoutes + resolvers.map { "\($0)/32" }).compactMap(Self.route)
            : [NEIPv4Route.default()]
        // A DNS address overlapping a bypass cannot be advertised while routed
        // outside. Subtract the DNS /32s from excluded prefixes and preserve
        // all remaining addresses rather than leaking those queries.
        let dnsIPs = resolvers.compactMap(Ipv4Routing.parseIPv4Literal)
        ipv4.excludedRoutes = routing.bypassCidrs.flatMap { prefix -> [NEIPv4Route] in
            guard let cidr = Ipv4Routing.parseCidr(prefix) else { return [] }
            return Self.exclude(network: cidr.network, bits: cidr.prefix, retaining: dnsIPs)
        }
        settings.ipv4Settings = ipv4
        // The current C bridge accepts IPv4 only. Capture IPv6 and never forward
        // it to that bridge; leaving the default route alone would leak traffic.
        let ipv6 = NEIPv6Settings(addresses: ["fd7d:6c61:6c75:6e65::2"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        let dnsSettings = NEDNSSettings(servers: resolvers)
        dnsSettings.matchDomains = [""]
        dnsSettings.matchDomainsNoSearch = true
        settings.dnsSettings = dnsSettings
        settings.mtu = NSNumber(value: mtu)
        TunnelLog.write("[VPN] apply network ip=\(ip) mtu=\(mtu) routes=\(routing.proxyCidrs.count)")

        setTunnelNetworkSettings(settings) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.runID == id, self.pendingStart != nil else { return }
                if let error {
                    TunnelLog.write("[VPN] setTunnelNetworkSettings failed: \(error.localizedDescription)")
                    self.fail(error, id)
                    return
                }
                self.startDeadline?.cancel()
                self.startDeadline = nil
                self.isConnected = true
                TunnelLog.write("[VPN] tunnel connected")
                self.finishStart(nil)
                self.readPackets(id)
            }
        }
    }

    private static func route(_ text: String) -> NEIPv4Route? {
        guard let cidr = Ipv4Routing.parseCidr(text) else { return nil }
        return NEIPv4Route(destinationAddress: PacketCodec.ipv4String(cidr.network),
                           subnetMask: PacketCodec.ipv4String(cidr.mask))
    }

    private static func exclude(network: UInt32, bits: Int, retaining: [UInt32]) -> [NEIPv4Route] {
        let mask: UInt32 = bits == 0 ? 0 : .max << (32 - bits)
        let inside = retaining.filter { $0 & mask == network }
        if inside.isEmpty {
            return [NEIPv4Route(destinationAddress: PacketCodec.ipv4String(network),
                                subnetMask: PacketCodec.ipv4String(mask))]
        }
        guard bits < 32 else { return [] }
        let sibling = network | (1 << (31 - bits))
        return exclude(network: network, bits: bits + 1, retaining: inside)
            + exclude(network: sibling, bits: bits + 1, retaining: inside)
    }

    private static func validIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return false }
        let headerSize = Int(bytes[0] & 15) * 4
        let size = Int(bytes[2]) * 256 + Int(bytes[3])
        return headerSize >= 20 && size >= headerSize && size == bytes.count
    }

    private func readPackets(_ id: UUID) {
        packetFlow.readPackets { [weak self] packets, protocols in
            self?.queue.async { [weak self] in
                guard let self, self.runID == id, self.isConnected, self.bridge != nil || self.soarBridge != nil || self.totsBridge != nil else { return }
                for (data, family) in zip(packets, protocols) where family.int32Value == AF_INET {
                    let bytes = [UInt8](data)
                    guard self.isConnected, Self.validIPv4(bytes) else { continue }
                    self.txBytes &+= UInt64(bytes.count)
                    self.bridge?.send(bytes)
                    self.soarBridge?.send(data)
                    self.totsBridge?.send(data)
                }
                if self.isConnected { self.readPackets(id) }
            }
        }
    }

    private func finishStart(_ error: Error?) {
        let callback = pendingStart
        pendingStart = nil
        callback?(error)
    }

    private func disconnect() {
        isConnected = false
        bridge?.stop()
        bridge = nil
        soarBridge?.stop()
        soarBridge = nil
        totsBridge?.stop()
        totsBridge = nil
        startDeadline?.cancel()
        startDeadline = nil
    }

    private func requestCoreStop(_ id: UUID) {
        guard runID == id, let core, !stopRequested, !hasCoreExited else { return }
        stopRequested = true
        // C stop need not return immediately. Never block lifecycle callbacks
        // on it, and reject a new start until both C calls have returned.
        stopCore(core, id: id, attempts: 20)
    }

    private func stopCore(_ core: NativeCore, id: UUID, attempts: Int) {
        guard runID == id, !hasCoreExited else { return }
        stopInFlight = true
        stopQueue.async {
            core.stop()
            self.queue.async {
                guard self.runID == id else { return }
                self.stopInFlight = false
                if self.hasCoreExited { self.finishCoreExit(); return }
                guard attempts > 0 else { return }
                // Retry to cover a stop that landed before the blocking entry
                // point set its running state.
                self.queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                    self?.stopCore(core, id: id, attempts: attempts - 1)
                }
            }
        }
    }

    private func fail(_ error: Error, _ id: UUID) {
        guard runID == id, pendingStart != nil || isConnected else { return }
        TunnelLog.write("[VPN] fail: \(error.localizedDescription)")
        let wasConnected = isConnected
        disconnect()
        finishStart(error)
        if core == nil { runID = nil } else { requestCoreStop(id) }
        if wasConnected { cancelTunnelWithError(error) }
    }

    private func coreExited(_ result: Int32, _ id: UUID) {
        guard runID == id else { return }
        TunnelLog.write("[CORE] exited code=\(result)")
        hasCoreExited = true
        fail(Failure.core(result), id)
        if !stopInFlight { finishCoreExit() }
    }

    private func finishCoreExit() {
        core?.uninstall()
        Self.setCallbackOwner(nil)
        core = nil
        runID = nil
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            TunnelLog.write("[VPN] stop reason=\(reason.rawValue)")
            self.disconnect()
            self.finishStart(Failure.bridge)
            if self.core == nil { self.runID = nil }
            else if let id = self.runID { self.requestCoreStop(id) }
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) { completionHandler() }
    override func wake() {}

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let request = (try? JSONSerialization.jsonObject(with: messageData)) as? [String: Any]
        let command = (request?["command"] as? String) ?? String(data: messageData, encoding: .utf8)
        queue.async {
            let response: [String: Any]
            switch command {
            case "stats", "status":
                let workers = TunnelLog.totsWorkerSnapshot()
                let activeWorkers = workers["workers"] ?? 0
                response = [
                    "configId": self.configID,
                    "tunnelIp": self.tunnelIP,
                    "protocol": self.protocolName,
                    "rxBytes": self.rxBytes,
                    "txBytes": self.txBytes,
                    "connected": self.isConnected,
                    "activeSessions": self.protocolName.caseInsensitiveCompare("ToTS") == .orderedSame
                        ? activeWorkers : 0,
                    "workers": activeWorkers,
                    "workersTarget": workers["workers_target"] ?? 0,
                    "workersVk": workers["workers_vk"] ?? 0,
                    "workersVkWorkspace": workers["workers_vk_workspace"] ?? 0,
                    "workersMax": workers["workers_max"] ?? 0,
                    "workersJazz": workers["workers_jazz"] ?? 0,
                    "workersYaDocs": workers["workers_ya_docs"] ?? 0,
                    "workersMailDocs": workers["workers_mail_docs"] ?? 0,
                    "workersCups": workers["workers_cups"] ?? 0,
                ]
            case "logs":
                // The app pulls extension diagnostics over the provider
                // message channel. This works even when the signed extension
                // cannot access the App Group container.
                response = ["lines": TunnelLog.take()]
            case "measure": response = ["error": "Native tunnel latency probe is not available."]
            default: completionHandler?(nil); return
            }
            completionHandler?(try? JSONSerialization.data(withJSONObject: response))
        }
    }
}

private struct NativeCore {
    let name: String
    let routing: Ipv4Routing
    let dnsAddress: String?
    let peer: String
    let hashes: String
    let password: String
    let workers: Int32
    let vkHashMode: String
    let vkAuthMode: String
    let captchaMode: String
    let fingerprint: String
    let clientIDs: String
    let obfs: String
    let turnTransport: String
    let turnHost: String
    let turnPort: String
    let validate: Bool
    let runtimeToken: String
    let deviceID: String

    init(config: [String: Any], settings: [String: Any]) throws {
        let requested = ((config["protocol"] as? String) ?? (settings["protocol"] as? String) ?? "CSQTT").uppercased()
        let kind: String
        if requested == "ROVS" { kind = "ROVS"; name = "RoVS" }
        else if requested.hasPrefix("CSQTTR") { kind = "CSQTTR"; name = "CSQTTR" }
        else if requested == "CSQTT 2.1.9" { kind = "CSQTT219"; name = "CSQTT 2.1.9" }
        else if requested.hasPrefix("CSQTT") { kind = "CSQTT"; name = "CSQTT" }
        else { throw PacketTunnelProvider.Failure.unsupported }
        let auth = settings["authMode"] as? String ?? "manual"
        let workspace = kind == "ROVS" && auth == "vkWorkspace"
        let auto = kind == "ROVS" && auth == "autoVk"
        peer = (config["peer"] as? String ?? settings["peer"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        password = config["password"] as? String ?? settings["password"] as? String ?? ""
        let profileHashes = (config["hashes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        hashes = workspace || auto ? "" : (profileHashes.isEmpty ? (settings["vkHashes"] as? String ?? "") : profileHashes)
        deviceID = settings["deviceId"] as? String ?? ""
        runtimeToken = auto ? (settings["rovsRuntimeToken"] as? String ?? "") : ""
        guard !peer.isEmpty, !password.isEmpty,
              workspace || auto || !hashes.isEmpty, !auto || !runtimeToken.isEmpty else {
            throw PacketTunnelProvider.Failure.configuration
        }
        workers = Int32(clamping: min(max(settings["workers"] as? Int ?? 9, 1), 127))
        vkHashMode = auto ? "auto_js" : "manual"
        vkAuthMode = workspace ? "workspace" : (auto ? "auto_js" : (settings["vkAuthMode"] as? String ?? "vkcalls"))
        captchaMode = settings["captchaMode"] as? String ?? "auto"
        fingerprint = settings["fingerprint"] as? String ?? "firefox"
        clientIDs = settings["clientIds"] as? String ?? "8202606,6287487"
        obfs = settings["obfs"] as? String ?? "video"
        turnTransport = settings["turnTransport"] as? String ?? "udp"
        turnHost = kind == "ROVS" ? settings["turnHost"] as? String ?? "" : ""
        turnPort = kind == "ROVS" ? settings["turnPort"] as? String ?? "" : ""
        validate = kind != "ROVS" && (settings["validateVkHashes"] as? Bool ?? false)
        let values = [peer, password, hashes, deviceID, runtimeToken, vkAuthMode, captchaMode, fingerprint, clientIDs,
                      obfs, turnTransport, turnHost, turnPort]
        guard values.allSatisfy({ !$0.utf8.contains(0) }) else { throw PacketTunnelProvider.Failure.configuration }

        if let configuredDns = settings["profileDnsIPv4"] {
            guard let address = configuredDns as? String, Ipv4Routing.parseIPv4Literal(address) != nil
            else { throw PacketTunnelProvider.Failure.configuration }
            dnsAddress = address
        } else {
            dnsAddress = nil
        }
        let host = URLComponents(string: "lalune://\(peer)")?.host ?? peer
        let required = Ipv4Routing.parseIPv4Literal(host).map { ["\(PacketCodec.ipv4String($0))/32"] } ?? []
        routing = Ipv4Routing.profile(settings: settings, requiredIPs: required, includeServices: false)
        guard Self.supports(routing, classifiesDomains: kind != "CSQTT219") else {
            throw PacketTunnelProvider.Failure.unsupported
        }
    }

    static func supports(_ routing: Ipv4Routing, classifiesDomains: Bool = false) -> Bool {
        let hasDomains = !routing.coreDomainRules.isEmpty
        return (classifiesDomains || !hasDomains)
            && (!routing.whitelist || !routing.proxyCidrs.isEmpty || hasDomains)
            && routing.coreDomainRules.count <= 256
            && routing.proxyCidrs.count + routing.bypassCidrs.count <= 256
    }

    func install(_ callback: csqtt_log_callback?) {
        switch name {
        case "RoVS": rovs_set_log_callback(callback)
        case "CSQTTR": csqttr_set_log_callback(callback)
        case "CSQTT 2.1.9": csqtt219_set_log_callback(callback)
        default: csqtt_set_log_callback(callback)
        }
    }

    func uninstall() { install(nil) }

    func stop() {
        switch name {
        case "RoVS": _ = rovs_stop()
        case "CSQTTR": _ = csqttr_stop()
        case "CSQTT 2.1.9": _ = csqtt219_stop()
        default: _ = csqtt_stop()
        }
    }

    func run(listen: String) -> Int32 {
        if name == "RoVS", rovs_prepare_session(runtimeToken.cString(using: .utf8)) != 0 { return -1 }
        let cstr: (String) -> [CChar]? = { $0.cString(using: .utf8) }
        let domainList = routing.coreDomainRules.joined(separator: ",")
        let ipList = routing.coreAllowlistCidrs.joined(separator: ",")
        let domainRouting = !domainList.isEmpty
        let ipRouting = !ipList.isEmpty
        switch name {
        case "RoVS":
            return rovs_run_extended(cstr(peer), cstr(hashes), cstr(password), cstr(listen), workers,
                cstr(vkHashMode), cstr(vkAuthMode), cstr(captchaMode), cstr(fingerprint), cstr(clientIDs),
                cstr(obfs), cstr(turnTransport), cstr("auto"), 0, cstr(""), cstr(turnHost), cstr(""), cstr(turnPort),
                validate, cstr(""), domainRouting, false, false, routing.coreClassifiesAllowlist,
                cstr(domainList), ipRouting, ipRouting, cstr(ipList), false)
        case "CSQTTR":
            return csqttr_run_extended(cstr(peer), cstr(hashes), cstr(password), cstr(listen), workers,
                cstr(vkHashMode), cstr(vkAuthMode), cstr(captchaMode), cstr(fingerprint), cstr(clientIDs),
                cstr(obfs), cstr(turnTransport), cstr("auto"), 0, cstr(""), cstr(""), cstr(""), cstr(""),
                validate, cstr(""), domainRouting, false, false, routing.coreClassifiesAllowlist,
                cstr(domainList), ipRouting, ipRouting, cstr(ipList), false)
        case "CSQTT 2.1.9":
            return csqtt219_run(cstr(peer), cstr(hashes), cstr(password), cstr(listen), workers,
                cstr(deviceID), cstr(vkHashMode), cstr(vkAuthMode), cstr(captchaMode), cstr(fingerprint),
                cstr(clientIDs), cstr(obfs), cstr(turnTransport), 0, cstr(""), cstr(""), cstr(""),
                false, validate, cstr(""))
        default:
            return csqtt_run(cstr(peer), cstr(hashes), cstr(password), cstr(listen), workers,
                cstr(vkHashMode), cstr(vkAuthMode), cstr(captchaMode), cstr(fingerprint), cstr(clientIDs),
                cstr(obfs), cstr(turnTransport), cstr("auto"), 0, cstr(""), cstr(""), cstr(""), cstr(""),
                validate, cstr(""), domainRouting, false, false, routing.coreClassifiesAllowlist,
                cstr(domainList), ipRouting, ipRouting, cstr(ipList), false)
        }
    }
}
