// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import java.net.InetAddress

/** Route-set compiler for VpnService on Android versions without excludeRoute. */
internal object Ipv4RouteSet {
    data class Prefix(val network: Long, val bits: Int) {
        val size: Long get() = 1L shl (32 - bits)
        fun address(): InetAddress = InetAddress.getByAddress(
            ByteArray(4) { i -> (network ushr ((3 - i) * 8)).toByte() }
        )
    }

    private const val END = 1L shl 32

    fun parse(input: String): Prefix? {
        val parts = input.trim().split('/')
        if (parts.size !in 1..2) return null
        val bits = if (parts.size == 2) parts[1].trim().toIntOrNull() ?: return null else 32
        if (bits !in 0..32) return null
        val octets = parts[0].trim().split('.')
        if (octets.size != 4) return null
        var address = 0L
        for (octet in octets) {
            if (octet.isEmpty() || octet.length > 3 || !octet.all { it in '0'..'9' }) return null
            val n = octet.toInt()
            if (n > 255) return null
            address = (address shl 8) or n.toLong()
        }
        val hostBits = 32 - bits
        return Prefix(address ushr hostBits shl hostBits, bits)
    }

    fun complement(excluded: Collection<Prefix>, limit: Int = 4096): List<Prefix> {
        val routes = ArrayList<Prefix>()
        fun emitRange(initial: Long, end: Long) {
            var start = initial
            while (start < end) {
                val alignment = if (start == 0L) END else start and -start
                val size = minOf(alignment, java.lang.Long.highestOneBit(end - start))
                check(routes.size < limit) { "Too many Android IPv4 routes" }
                routes.add(Prefix(start, 32 - java.lang.Long.numberOfTrailingZeros(size)))
                start += size
            }
        }
        var cursor = 0L
        for (prefix in excluded.sortedBy { it.network }) {
            emitRange(cursor, prefix.network)
            cursor = maxOf(cursor, prefix.network + prefix.size)
        }
        emitRange(cursor, END)
        return routes
    }
}
