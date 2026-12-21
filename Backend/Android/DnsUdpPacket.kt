// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

/** IPv4 envelope for the VpnService's synthetic UDP/53 resolver. */
internal object DnsUdpPacket {
    const val VIRTUAL_IP = "198.18.53.53"
    const val LOCAL_PORT = 15353
    private val address = byteArrayOf(198.toByte(), 18, 53, 53)

    data class Query(val source: ByteArray, val port: Int, val dns: ByteArray)

    private fun read16(b: ByteArray, i: Int) =
        ((b[i].toInt() and 255) shl 8) or (b[i + 1].toInt() and 255)

    private fun put16(b: ByteArray, i: Int, value: Int) {
        b[i] = (value ushr 8).toByte()
        b[i + 1] = value.toByte()
    }

    private fun checksum(b: ByteArray, start: Int, end: Int, seed: Int = 0): Int {
        var sum = seed
        var i = start
        while (i + 1 < end) { sum += read16(b, i); i += 2 }
        if (i < end) sum += (b[i].toInt() and 255) shl 8
        while (sum ushr 16 != 0) sum = (sum and 65535) + (sum ushr 16)
        return sum.inv() and 65535
    }

    fun targetsResolver(packet: ByteArray, size: Int): Boolean =
        size in 20..packet.size && (packet[0].toInt() and 0xf0) == 0x40 &&
            address.indices.all { i -> packet[16 + i] == address[i] }

    fun query(packet: ByteArray, size: Int, mtu: Int): Query? {
        if (!targetsResolver(packet, size) || packet[9].toInt() != 17 ||
            read16(packet, 2) != size || read16(packet, 6) and 0x3fff != 0 || size > mtu) return null
        val header = (packet[0].toInt() and 0xf) * 4
        if (header != 20 || size < header + 20 || read16(packet, header + 2) != 53) return null
        val length = read16(packet, header + 4)
        val port = read16(packet, header)
        if (port == 0 || length != size - header) return null
        val dns = packet.copyOfRange(header + 8, size)
        if (dns[2].toInt() and 0x80 != 0 || read16(dns, 4) != 1) return null
        return Query(packet.copyOfRange(12, 16), port, dns)
    }

    fun reply(query: Query, answer: ByteArray, size: Int, mtu: Int): ByteArray? {
        if (size !in 12..answer.size || size > mtu - 28 ||
            read16(query.dns, 0) != read16(answer, 0) || answer[2].toInt() and 0x80 == 0) return null
        val packet = ByteArray(size + 28)
        packet[0] = 0x45
        put16(packet, 2, packet.size)
        put16(packet, 6, 0x4000)
        packet[8] = 64
        packet[9] = 17
        address.copyInto(packet, 12)
        query.source.copyInto(packet, 16)
        put16(packet, 10, checksum(packet, 0, 20))
        put16(packet, 20, 53)
        put16(packet, 22, query.port)
        val udpSize = size + 8
        put16(packet, 24, udpSize)
        answer.copyInto(packet, 28, 0, size)
        val pseudoHeader = read16(packet, 12) + read16(packet, 14) + read16(packet, 16) +
            read16(packet, 18) + 17 + udpSize
        val udpChecksum = checksum(packet, 20, packet.size, pseudoHeader)
        put16(packet, 26, if (udpChecksum == 0) 65535 else udpChecksum)
        return packet
    }
}
