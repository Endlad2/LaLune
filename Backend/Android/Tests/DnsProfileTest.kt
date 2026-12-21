// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import org.json.JSONObject

fun main() {
    fun profile(mode: String, address: String = "") = JSONObject()
        .put("dns_type", mode).put("dns_address", address)
    fun args(mode: String, address: String) = checkNotNull(DnsProfile.proxyArgs(profile(mode, address))).toList()
    check(args("doh", "https://cloudflare-dns.com/dns-query|1.1.1.1") ==
        listOf("--mode", "doh", "--port", "15353", "--doh", "1.1.1.1:443,cloudflare-dns.com,/dns-query"))
    check(args("dot", "tls://dns.google|8.8.8.8").last() == "8.8.8.8:853,dns.google")
    check(args("doq", "quic://unfiltered.adguard-dns.com|94.140.14.140").last() ==
        "94.140.14.140:853,unfiltered.adguard-dns.com")
    check(DnsProfile.proxyArgs(profile("dns", "77.88.8.8")) == null)
    val auto = profile("auto").put("dns_auto", JSONObject()
        .put("doq", "").put("dns", "9.9.9.9"))
    check(DnsProfile.proxyArgs(auto)?.toList() ==
        listOf("--mode", "auto", "--port", "15353", "--doq", "off", "--dns", "9.9.9.9:53"))
    check(runCatching { args("doh", "http://cloudflare-dns.com/dns-query|1.1.1.1") }.isFailure)
    check(runCatching { DnsProfile.validate(profile("dns", "127.0.0.1")) }.isFailure)
    check(runCatching { args("doh", "https://1.1.1.1/dns-query") }.isFailure)
    println("Android DNS fields and native high-port resolver arguments: passed")
}
