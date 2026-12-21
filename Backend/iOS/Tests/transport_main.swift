// SPDX-License-Identifier: Apache-2.0
//
// Автономные тесты чистых частей iOS-транспорта: Ipv4Routing и DNS.
// Запускаются на Linux без Xcode и без Network.framework:
//
//   Backend/iOS/Tests/run-transport-tests.sh
//
// Собираются только Foundation-only файлы. Стиль — простой самодельный
// assert-раннер, чтобы не тянуть XCTest в Linux-сборку.

import Foundation

// MARK: - Мини-раннер

final class TestRunner {
    private var passed = 0
    private var failed = 0
    private var current = ""

    func suite(_ name: String) {
        current = name
        print("\n== \(name) ==")
    }

    func check(_ condition: Bool, _ message: String, file: StaticString = #file,
               line: UInt = #line) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("  FAIL [\(current)] \(message) (line \(line))")
        }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ message: String,
                             line: UInt = #line) {
        check(actual == expected, "\(message): ожидалось \(expected), получено \(actual)",
              line: line)
    }

    func finish() -> Int32 {
        print("\n----------------------------------------")
        print("Пройдено: \(passed), провалено: \(failed)")
        if failed == 0 {
            print("РЕЗУЛЬТАТ: OK")
            return 0
        }
        print("РЕЗУЛЬТАТ: FAILED")
        return 1
    }
}

let runner = TestRunner()

func address(_ string: String) -> UInt32 {
    guard let value = PacketCodec.ipv4Address(string) else {
        fatalError("тест содержит некорректный адрес: \(string)")
    }
    return value
}

// MARK: - Ipv4Routing: CIDR

func testRoutingCidr() {
    runner.suite("Ipv4Routing: CIDR-совпадения и границы")

    let routing = Ipv4Routing(localRanges: true, extraCidrs: ["203.0.113.0/24"])

    runner.check(routing.matches(address("10.1.2.3")), "10.1.2.3 в 10.0.0.0/8")
    runner.check(routing.matches(address("10.255.255.255")), "верхняя граница 10.0.0.0/8")
    runner.check(!routing.matches(address("11.0.0.1")), "11.0.0.1 вне 10.0.0.0/8")
    runner.check(routing.matches(address("127.0.0.1")), "loopback")
    runner.check(routing.matches(address("192.168.1.1")), "192.168.0.0/16")
    runner.check(routing.matches(address("172.16.0.1")), "нижняя граница 172.16.0.0/12")
    runner.check(routing.matches(address("172.31.255.255")), "верхняя граница 172.16.0.0/12")
    runner.check(!routing.matches(address("172.32.0.1")), "172.32.0.1 вне 172.16.0.0/12")
    runner.check(routing.matches(address("169.254.10.10")), "link-local")
    runner.check(routing.matches(address("224.0.0.1")), "multicast 224.0.0.0/4")
    runner.check(routing.matches(address("239.255.255.255")), "верх multicast")
    runner.check(!routing.matches(address("240.0.0.0")) == false, "240.0.0.0/4 покрывает 240.0.0.0")
    runner.check(routing.matches(address("255.255.255.255")), "broadcast /32")
    runner.check(routing.matches(address("203.0.113.77")), "пользовательский /24")
    runner.check(!routing.matches(address("203.0.114.1")), "за пределами /24")
    runner.check(routing.matches(address("0.1.2.3")), "0.0.0.0/8")

    // Без локальных диапазонов остаётся только пользовательское правило.
    let narrow = Ipv4Routing(localRanges: false, extraCidrs: ["203.0.113.0/24"])
    runner.check(!narrow.matches(address("10.0.0.1")), "localRanges=false не добавляет 10/8")
    runner.check(narrow.matches(address("203.0.113.1")), "явный CIDR работает без localRanges")
}

func testRoutingValidation() {
    runner.suite("Ipv4Routing: валидация и мусор")

    let routing = Ipv4Routing(localRanges: false, extraCidrs: [
        "192.0.2.0/24",
        "192.0.2.0/24",        // дубль
        "192.0.2.5/24",        // тот же диапазон, другой хост
        "10.0.0.0/33",         // префикс вне диапазона
        "10.0.0.0/-1",
        "10.0.0.0/",
        "10.0.0.0/abc",
        "300.1.1.1/8",         // октет > 255
        "10.0.0/8",            // три октета
        "1.2.3.4.5/8",
        "",                    // пустая строка
        "   ",
        "192.0.2.0/24 ",       // пробелы по краям — валидно
        "198.51.100.0 / 24",   // пробелы вокруг «/» — валидно
        "not-a-cidr",
        "::1/128",             // IPv6 не наш
    ])

    runner.equal(routing.bypassCidrs, ["192.0.2.0/24", "198.51.100.0/24"],
                 "в bypassCidrs остаются только валидные уникальные записи")
    runner.check(routing.matches(address("192.0.2.200")), "192.0.2.0/24")
    runner.check(routing.matches(address("198.51.100.7")), "CIDR с пробелами разобран")
    runner.check(!routing.matches(address("10.0.0.1")), "битые записи не попали в правила")
    runner.check(!routing.matches(address("198.51.101.1")), "чужая сеть не матчится")

    // /32 и /0 — граничные префиксы.
    let host32 = Ipv4Routing(localRanges: false, extraCidrs: ["1.2.3.4/32"])
    runner.check(host32.matches(address("1.2.3.4")), "/32 попадает ровно в свой адрес")
    runner.check(!host32.matches(address("1.2.3.5")), "/32 не покрывает соседний адрес")
    runner.check(!host32.matches(address("1.2.3.3")), "/32 не покрывает предыдущий адрес")

    let all = Ipv4Routing(localRanges: false, extraCidrs: ["5.6.7.8/0"])
    runner.check(all.matches(address("200.0.0.1")), "/0 покрывает всё")
    runner.check(all.matches(address("0.0.0.0")), "/0 покрывает нулевой адрес")

    // Дедупликация: 10.1.2.3/8 нормализуется к 10.0.0.0/8.
    let dedup = Ipv4Routing(localRanges: false, extraCidrs: ["10.1.2.3/8", "10.0.0.0/8"])
    runner.equal(dedup.bypassCidrs, ["10.0.0.0/8"], "CIDR нормализуется и дедуплицируется")
}

func testRoutingDefaults() {
    runner.suite("Ipv4Routing: встроенные списки")

    runner.equal(Ipv4Routing.localCidrs.count, 9, "localCidrs содержит 9 диапазонов")
    for cidr in ["0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16",
                 "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4",
                 "240.0.0.0/4", "255.255.255.255/32"] {
        runner.check(Ipv4Routing.localCidrs.contains(cidr), "localCidrs содержит \(cidr)")
    }
    for cidr in Ipv4Routing.localCidrs {
        runner.check(Ipv4Routing.parseCidr(cidr) != nil, "localCidrs: \(cidr) валиден")
    }

    let services = Ipv4Routing.serviceDomains
    for domain in ["vk.com", "vk.ru", "vk.me", "vkvideo.ru", "userapi.com",
                   "vk-cdn.net", "mycdn.me", "id.vk.com", "login.vk.com",
                   "oauth.vk.ru", "reg.vk.com", "api.vk.com", "calls.vk.com",
                   "turn.vk.com", "max.ru", "oneme.ru", "github.com",
                   "githubusercontent.com", "objects.githubusercontent.com",
                   "raw.githubusercontent.com", "disk.yandex.ru", "yandex.net",
                   "lalune"] {
        runner.check(services.contains(domain), "serviceDomains содержит \(domain)")
    }
    runner.check(!services.contains("example.com"), "serviceDomains без мусора")
    runner.equal(Set(services).count, services.count, "serviceDomains без дублей")

    // localRanges=true и bypassArgument.
    let routing = Ipv4Routing(localRanges: true,
                              extraCidrs: ["203.0.113.0/24"],
                              extraDomains: ["example.org", "Example.ORG."])
    runner.equal(routing.bypassCidrs.count, 10, "9 локальных + 1 пользовательский")
    runner.equal(routing.bypassArgument,
                 "0.0.0.0/8,10.0.0.0/8,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,"
                 + "192.168.0.0/16,224.0.0.0/4,240.0.0.0/4,255.255.255.255/32,203.0.113.0/24",
                 "bypassArgument — точечные CIDR в порядке добавления")
    runner.check(!routing.bypassArgument.contains("167772160"),
                 "bypassArgument не содержит сырых UInt32-значений")
    runner.check(routing.bypassArgument.contains("10.0.0.0/8"), "bypassArgument содержит 10.0.0.0/8")
    runner.equal(routing.bypassDomains, ["example.org"], "домены нормализованы и без дублей")

    // includeServices не дублирует то, что уже передали в extraDomains.
    let withServices = Ipv4Routing(localRanges: false,
                                   extraDomains: ["vk.com", "my.example"],
                                   includeServices: true)
    runner.equal(withServices.bypassDomains.first, "vk.com", "serviceDomains идут первыми")
    runner.equal(Set(withServices.bypassDomains).count, withServices.bypassDomains.count,
                 "includeServices не создаёт дублей")
    runner.check(withServices.bypassDomains.contains("my.example"),
                 "пользовательский домен сохранён")
}

// MARK: - Ipv4Routing: домены

func testRoutingDomains() {
    runner.suite("Ipv4Routing: суффиксы доменов")

    let routing = Ipv4Routing(localRanges: false, extraDomains: [
        "vk.com", "userapi.com", "lalune", ".Example.ORG.", "  spaced.com  ",
        "port.example:443", "", "bad domain.com",
    ])

    runner.check(routing.matchesDomain("vk.com"), "точное совпадение")
    runner.check(routing.matchesDomain("api.vk.com"), "поддомен первого уровня")
    runner.check(routing.matchesDomain("a.b.c.vk.com"), "глубокий поддомен")
    runner.check(routing.matchesDomain("VK.COM"), "регистр не важен")
    runner.check(routing.matchesDomain("api.vk.com:443"), "порт в запросе отбрасывается")
    runner.check(!routing.matchesDomain("notvk.com"), "notvk.com не матчится")
    runner.check(!routing.matchesDomain("vk.com.evil.net"), "vk.com в середине не матчится")
    runner.check(!routing.matchesDomain("evil-vk.com"), "постфикс без точки-границы не матчится")
    runner.check(routing.matchesDomain("cdn.userapi.com"), "второй суффикс")
    runner.check(routing.matchesDomain("lalune"), "домен без точки")
    runner.check(routing.matchesDomain("api.lalune"), "поддомен домена без точки")
    runner.check(!routing.matchesDomain("notlalune"), "notlalune не матчится")
    runner.check(routing.matchesDomain("example.org"), "ведущая/хвостовая точка нормализованы")
    runner.check(routing.matchesDomain("deep.example.org"), "и его поддомены")
    runner.check(routing.matchesDomain("spaced.com"), "пробелы по краям обрезаны")
    runner.check(routing.matchesDomain("port.example"), "порт отброшен при нормализации")
    runner.check(routing.matchesDomain("port.example:8080"), "порт в запросе отброшен")
    runner.check(!routing.matchesDomain(""), "пустая строка не матчится")
    runner.check(!routing.matchesDomain("bad domain.com"), "домен с пробелом внутри не матчится")

    runner.equal(routing.bypassDomains,
                 ["vk.com", "userapi.com", "lalune", "example.org", "spaced.com",
                  "port.example"],
                 "невалидные домены отброшены, валидные нормализованы")
}

// MARK: - Split routing

func testSplitRouting() {
    runner.suite("Native split routing")
    let settings = ["ipRoutingMode": "whitelist", "ipRoutingIps": "203.0.113.8 / 30\n10.1.1.1",
                    "iosRoutingDomains": "Example.org.\napi.vk.com\nhttps://invalid/path"]
    let policy = Ipv4Routing.profile(settings: settings, requiredIPs: ["203.0.113.8"], includeServices: true)
    runner.check(policy.whitelist, "whitelist changes unmatched traffic to direct")
    runner.equal(policy.proxyCidrs, ["203.0.113.9/32", "203.0.113.10/31"], "exclude peer and LAN from proxy CIDRs")
    runner.equal(policy.proxyDomains, ["example.org"], "exclude service and malformed domains")
    runner.equal(policy.coreDomainRules, ["example.org"], "native classifier receives normalized allowlist")
    runner.check(policy.coreClassifiesAllowlist, "domain allowlist needs OS default-route capture")
    runner.equal(policy.coreAllowlistCidrs, policy.proxyCidrs, "domain and IP allowlists are a union")
    let ipOnly = Ipv4Routing.profile(settings: ["ipRoutingMode": "whitelist", "ipRoutingIps": "203.0.113.8"],
                                    requiredIPs: [], includeServices: false)
    runner.check(!ipOnly.coreClassifiesAllowlist, "IP-only allowlist keeps OS split routes")
    runner.check(ipOnly.coreAllowlistCidrs.isEmpty, "no duplicate classification for IP-only routing")
    let blacklist = Ipv4Routing.profile(settings: ["ipRoutingIps": "203.0.113.8",
                                                    "iosRoutingDomains": "example.org"],
                                        requiredIPs: [], includeServices: false)
    runner.check(!blacklist.whitelist, "preserve default global proxy")
    runner.equal(blacklist.coreDomainRules, ["example.org"], "native classifier receives normalized denylist")
    runner.check(!blacklist.coreClassifiesAllowlist, "denylist keeps default tunnel")
    runner.check(blacklist.matchesDomain("sub.example.org"), "blacklist matches domain at a label boundary")
    runner.check(blacklist.bypassCidrs.contains("203.0.113.8/32"), "blacklist exports user IP as direct")
}

// MARK: - Запуск

// @main, а не top-level код: файл называется transport_main.swift (префикс
// обязателен, каталог Tests делят два агента), поэтому точкой входа служит
// атрибут, а не имя main.swift.
@main
struct TransportTests {
    static func main() {
        testRoutingCidr()
        testRoutingValidation()
        testRoutingDefaults()
        testRoutingDomains()
        testSplitRouting()
        testResolverLiteralAndCache()
        testResolverCoalescing()
        testResolverIgnoresForeignIDs()
        testResolverFailover()
        testResolverErrorsAndEviction()

        exit(runner.finish())
    }
}
