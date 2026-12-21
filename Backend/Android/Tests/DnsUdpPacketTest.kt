// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

fun main() {
    val raw = ByteArray(47)
    fun put(i: Int, v: Int) { raw[i] = (v shr 8).toByte(); raw[i + 1] = v.toByte() }
    raw[0] = 0x45
    put(2, raw.size)
    raw[9] = 17
    byteArrayOf(10, 0, 0, 2).copyInto(raw, 12)
    byteArrayOf(198.toByte(), 18, 53, 53).copyInto(raw, 16)
    put(20, 49152); put(22, 53); put(24, raw.size - 20)
    val query = byteArrayOf(0x71, 0x22, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 97, 0, 0, 1, 0, 1)
    query.copyInto(raw, 28)
    val parsed = checkNotNull(DnsUdpPacket.query(raw, raw.size, 1300))
    check(parsed.port == 49152 && parsed.dns.contentEquals(query))
    val answer = query.copyOf()
    answer[2] = 0x81.toByte()
    val reply = checkNotNull(DnsUdpPacket.reply(parsed, answer, answer.size, 1300))
    check(reply.copyOfRange(12, 16).contentEquals(raw.copyOfRange(16, 20)))
    check(reply.copyOfRange(16, 20).contentEquals(raw.copyOfRange(12, 16)))
    check(reply.copyOfRange(20, 24).contentEquals(byteArrayOf(0, 53, 192.toByte(), 0)))
    fun sum(bytes: ByteArray): Int {
        var value = bytes.indices.step(2).sumOf { i ->
            ((bytes[i].toInt() and 255) shl 8) or (bytes.getOrElse(i + 1) { 0 }.toInt() and 255)
        }
        while (value > 65535) value = (value and 65535) + (value ushr 16)
        return value
    }
    check(sum(reply.copyOfRange(0, 20)) == 65535)
    check(sum(reply.copyOfRange(12, 20) + byteArrayOf(0, 17, 0, 27) + reply.copyOfRange(20, reply.size)) == 65535)
    check(DnsUdpPacket.reply(parsed, answer, answer.size, 46) == null)
    answer[1] = 1
    check(DnsUdpPacket.reply(parsed, answer, answer.size, 1300) == null)
    raw[9] = 6
    check(DnsUdpPacket.targetsResolver(raw, raw.size))
    check(DnsUdpPacket.query(raw, raw.size, 1300) == null)
    raw[9] = 17
    put(6, 0x2000)
    check(DnsUdpPacket.query(raw, raw.size, 1300) == null)
    put(6, 0)
    put(24, 19)
    check(DnsUdpPacket.query(raw, raw.size, 1300) == null)
    raw[19] = 54
    check(!DnsUdpPacket.targetsResolver(raw, raw.size))
    println("Android DNS UDP packet, checksums, malformed input, TCP and oversize: passed")
}
