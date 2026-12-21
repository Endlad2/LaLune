// SPDX-License-Identifier: Apache-2.0
//
// Сборка deeplink-а для стороннего приложения incy: именно оно поднимает
// системный VPN, а мы отдаём ему адрес своего SOCKS5-прокси и список
// исключений, которые должны идти мимо туннеля.
//
// Foundation only: файл компилируется и тестируется на Linux.

import Foundation

struct IncyConfig {

    // MARK: - Шаблон

    /// INCY imports a SOCKS server from a protocol URI in the path. The old
    /// query-form (`?socks5=...`) opened INCY but was not a supported import.
    static let defaultTemplate =
        "incy://add/socks://{host}:{port}#{name}"

    /// The subscription endpoint is served by LaLune's local HTTP API. Using
    /// a subscription lets INCY import both the SOCKS server and its routing
    /// profile in one documented import flow.
    static let subscriptionEndpoint =
        "http://127.0.0.1:1062/vpn/incy-subscription"
    static let socksPort: UInt16 = 1180

    /// INCY's documented command to start its currently selected server.
    static let connectURL = URL(string: "incy://connect")

    // MARK: - Поля

    /// Адрес, на котором слушает наш SOCKS5-прокси (loopback).
    var host: String
    /// Фактический порт прокси (не 0 — иначе incy подключится в никуда).
    var port: UInt16
    /// Человекочитаемое имя профиля в incy.
    var name: String
    /// CIDR-исключения, которые нужно отдать incy дополнительно к локальным.
    var bypassCidrs: [String]
    /// Доменные исключения (суффиксы), которые идут напрямую.
    var bypassDomains: [String]

    var whitelist: Bool
    var proxyCidrs: [String]
    var proxyDomains: [String]

    init(host: String = "127.0.0.1",
         port: UInt16,
         name: String = "LaLune",
         bypassCidrs: [String] = [],
         bypassDomains: [String] = [], whitelist: Bool = false,
         proxyCidrs: [String] = [], proxyDomains: [String] = []) {
        self.host = host
        self.port = port
        self.name = name
        self.bypassCidrs = bypassCidrs
        self.bypassDomains = bypassDomains
        self.whitelist = whitelist
        self.proxyCidrs = proxyCidrs
        self.proxyDomains = proxyDomains
    }

    // MARK: - Аргументы

    /// CIDR-список для incy: пользовательские записи плюс локальные диапазоны,
    /// без дублей и с сохранением порядка. Невалидные CIDR отбрасываются —
    /// иначе incy получит мусор и может отвергнуть профиль целиком.
    var bypassArgument: String {
        var result: [String] = []
        var seen = Set<String>()
        for raw in bypassCidrs + Ipv4Routing.localCidrs {
            guard let parsed = Ipv4Routing.parseCidr(raw) else { continue }
            let key = "\(PacketCodec.ipv4String(parsed.network))/\(parsed.prefix)"
            guard seen.insert(key).inserted else { continue }
            result.append(key)
        }
        return result.joined(separator: ",")
    }

    /// Доменный список для incy (через запятую, без дублей).
    var domainArgument: String {
        var result: [String] = []
        var seen = Set<String>()
        for raw in bypassDomains {
            guard let domain = Ipv4Routing.normalizeDomain(raw) else { continue }
            guard seen.insert(domain).inserted else { continue }
            result.append(domain)
        }
        return result.joined(separator: ",")
    }

    /// A one-time routing profile that keeps the core's own network sockets
    /// outside INCY's proxy, preventing the core UDP transport from looping
    /// back into the local SOCKS server.
    var routingProfileLink: String {
        let profile: [String: Any] = [
            "Name": "LaLune Core Bypass",
            "GlobalProxy": whitelist ? "false" : "true",
            "RouteOrder": "direct-block-proxy",
            "LastUpdated": String(Int(Date().timeIntervalSince1970)),
            // Keep the profile self-contained. INCY accepts defaults for these
            // fields, but explicit DNS settings avoid depending on a client
            // version's defaults when the profile is imported from iOS.
            "RemoteDNSType": "DoH",
            "RemoteDNSDomain": "https://cloudflare-dns.com/dns-query",
            "RemoteDNSIP": "1.1.1.1",
            "DomesticDNSType": "DoU",
            "DomesticDNSIP": "8.8.8.8",
            "DomainStrategy": "IPIfNonMatch",
            "FakeDNS": "false",
            "DirectIp": bypassArgument.split(separator: ",").map(String.init),
            "DirectSites": domainArgument.split(separator: ",").map(String.init),
            "ProxyIp": proxyCidrs,
            "ProxySites": proxyDomains,
            "BlockIp": [String](),
            "BlockSites": [String](),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: profile, options: [.sortedKeys]) else {
            return ""
        }
        let encoded = json.base64EncodedString()
        // Use INCY's canonical path form rather than the legacy query form.
        // This avoids iOS URL query parsing differences that can make INCY
        // report "routing data not found" even though the payload is present.
        // Percent-encode the standard Base64 as one path segment so `/`, `+`
        // and `=` cannot be mistaken for URL delimiters.
        let safeData = IncyConfig.percentEncode(encoded, allowComma: false)
        return "incy://routing/onadd/\(safeData)"
    }

    var routingProfileURL: URL? {
        URL(string: routingProfileLink)
    }

    /// Plain-text body accepted by INCY's subscription importer. The routing
    /// link follows the server link so both are installed from one URL.
    var subscriptionContents: String {
        let server = "socks://\(host):\(port)#\(name)"
        return server + "\n" + routingProfileLink + "\n"
    }

    func subscriptionImportURL(endpoint: String = IncyConfig.subscriptionEndpoint) -> URL? {
        URL(string: "incy://add/\(endpoint)")
    }

    // MARK: - URL

    /// Собирает deeplink. `template == nil` — использовать стандартный шаблон.
    /// Известные плейсхолдеры заменяются, неизвестные остаются в тексте.
    func url(template: String? = nil) -> URL? {
        let pattern: String
        if let template = template, !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pattern = template
        } else {
            pattern = IncyConfig.defaultTemplate
        }

        let values: [(String, String)] = [
            ("{host}", encode(host)),
            ("{port}", String(port)),
            ("{name}", encode(name)),
            ("{bypass}", encodeList(bypassArgument)),
            ("{bypassDomains}", encodeList(domainArgument)),
        ]

        var result = pattern
        for (placeholder, value) in values {
            result = result.replacingOccurrences(of: placeholder, with: value)
        }
        // Неизвестные плейсхолдеры не подставляем, но и не оставляем «сырыми»
        // фигурными скобками: с ними URL(string:) вернул бы nil и incy не
        // открылся бы вовсе.
        result = result.replacingOccurrences(of: "{", with: "%7B")
            .replacingOccurrences(of: "}", with: "%7D")
        return URL(string: result)
    }

    // MARK: - Диагностика

    /// Проверка payload до открытия внешнего приложения.
    var routingPayloadIsValid: Bool {
        guard let marker = routingProfileLink.range(of: "incy://routing/onadd/") else { return false }
        let encoded = String(routingProfileLink[marker.upperBound...])
        guard let decoded = encoded.removingPercentEncoding,
              let data = Data(base64Encoded: decoded),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["Name"] as? String == "LaLune Core Bypass"
            && object["GlobalProxy"] as? String == (whitelist ? "false" : "true")
            && object["ProxyIp"] as? [String] == proxyCidrs
            && object["ProxySites"] as? [String] == proxyDomains
            && object["DirectIp"] is [String]
            && object["DirectSites"] is [String]
    }

    /// Плоский словарь для `/vpn/incy`: без секретов, только то, что реально
    /// уходит в incy.
    func diagnostics() -> [String: Any] {
        [
            "host": host,
            "port": Int(port),
            "url": url(template: nil)?.absoluteString ?? "",
            "subscriptionUrl": subscriptionImportURL()?.absoluteString ?? "",
            "routingProfileUrl": routingProfileURL?.absoluteString ?? "",
            "routingPayloadValid": routingPayloadIsValid,
            "bypassCount": bypassArgument.isEmpty ? 0 : bypassArgument.split(separator: ",").count,
            "domainCount": domainArgument.isEmpty ? 0 : domainArgument.split(separator: ",").count,
        ]
    }

    // MARK: - Percent-encoding

    /// Кодирует значение целиком (включая запятые и слэши) по RFC 3986:
    /// незакодированными остаются только unreserved-символы.
    private func encode(_ value: String) -> String {
        IncyConfig.percentEncode(value, allowComma: false)
    }

    /// Кодирует список поэлементно и склеивает запятой: разделитель списка
    /// должен остаться литеральным, а мусор внутри элемента — экранироваться.
    private func encodeList(_ list: String) -> String {
        guard !list.isEmpty else { return "" }
        return list.split(separator: ",", omittingEmptySubsequences: false)
            .map { IncyConfig.percentEncode(String($0), allowComma: false) }
            .joined(separator: ",")
    }

    private static func percentEncode(_ value: String, allowComma: Bool) -> String {
        var output = ""
        output.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                output.append(Character(UnicodeScalar(byte)))
            case 0x2C where allowComma:
                output.append(",")
            default:
                output += String(format: "%%%02X", byte)
            }
        }
        return output
    }
}
