// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import java.net.Inet4Address
import java.net.InetAddress
import java.net.URI
import java.net.UnknownHostException
import org.json.JSONObject

internal object DnsProfile {
    val encryptedModes = listOf("auto", "doq", "doh", "dot")
    private val transports = listOf("doq", "doh", "dot", "dns")

    private data class Endpoint(val mode: String, val address: String?, val host: String, val port: Int, val path: String)

    private fun ipv4(value: String): String {
        val parts = value.split('.')
        require(parts.size == 4 && parts.all {
            val n = it.toIntOrNull()
            n != null && n in 0..255 && n.toString() == it
        }) { "Укажите IPv4 DNS-сервера" }
        require(value != "0.0.0.0" && value != "255.255.255.255" &&
            parts.first().toInt() != 127 && parts.first().toInt() !in 224..239) { "Недопустимый IPv4 DNS-сервера" }
        return value
    }

    private fun parse(mode: String, value: String): Endpoint {
        val address = value.trim()
        require(address.length in 1..512 && address.none { it.isISOControl() || it.isWhitespace() })
        if (mode == "dns") return Endpoint(mode, ipv4(address), "", 53, "")
        val fields = address.split('|')
        require(fields.size <= 2)
        val scheme = when (mode) { "doq" -> "quic"; "doh" -> "https"; "dot" -> "tls"; else -> error("Неизвестный тип DNS") }
        val url = URI(fields.first())
        val host = requireNotNull(url.host).lowercase()
        require(url.scheme == scheme && url.rawUserInfo == null && url.rawQuery == null && url.rawFragment == null)
        require(host.length <= 253 && '.' in host && !host.all { it.isDigit() || it == '.' })
        val path = url.rawPath.orEmpty()
        if (mode == "doh") require(path.startsWith('/') && path.length > 1 && !path.startsWith("//") && ',' !in path)
        else require(path.isEmpty() || path == "/")
        val port = if (url.port == -1) (if (mode == "doh") 443 else 853) else url.port
        require(port in 1..65535)
        return Endpoint(mode, fields.getOrNull(1)?.let(::ipv4), host, port, path)
    }

    private fun flags(endpoint: Endpoint): String {
        val ip = endpoint.address ?: InetAddress.getAllByName(endpoint.host)
            .firstOrNull { it is Inet4Address }?.hostAddress?.let(::ipv4)
            ?: throw UnknownHostException("Не найден IPv4 DNS. Укажите bootstrap после |.")
        val address = "$ip:${endpoint.port}"
        return when (endpoint.mode) {
            "dns" -> address
            "doh" -> "$address,${endpoint.host},${endpoint.path}"
            else -> "$address,${endpoint.host}"
        }
    }

    fun validate(profile: JSONObject) {
        val mode = profile.optString("dns_type")
        require(mode in transports || mode == "auto")
        if (mode != "auto") {
            parse(mode, profile.optString("dns_address"))
            return
        }
        require(profile.optString("dns_address").isBlank())
        val auto = profile.optJSONObject("dns_auto") ?: return
        require(auto.keys().asSequence().all { it in transports })
        require(transports.any { !auto.has(it) || auto.optString(it).isNotBlank() })
        for (transport in transports) {
            auto.optString(transport).takeIf { it.isNotBlank() }?.let { parse(transport, it) }
        }
    }

    fun proxyArgs(profile: JSONObject): Array<String>? {
        validate(profile)
        val mode = profile.optString("dns_type")
        if (mode == "dns") return null
        val result = mutableListOf("--mode", mode, "--port", DnsUdpPacket.LOCAL_PORT.toString())
        if (mode == "auto") {
            val auto = profile.optJSONObject("dns_auto")
            if (auto != null) {
                for (transport in transports) {
                    if (!auto.has(transport)) continue
                    val value = auto.optString(transport)
                    val flag = if (value.isBlank()) "off" else try {
                        flags(parse(transport, value))
                    } catch (_: UnknownHostException) {
                        // This explicit custom upstream failed bootstrap. Do not retry
                        // the factory default of the same transport behind the user's back.
                        "off"
                    }
                    result += listOf("--$transport", flag)
                }
            }
        } else {
            result += listOf("--$mode", flags(parse(mode, profile.optString("dns_address"))))
        }
        return result.toTypedArray()
    }
}
