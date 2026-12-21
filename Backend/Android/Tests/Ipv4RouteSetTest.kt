// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

fun main() {
    fun prefix(s: String) = checkNotNull(Ipv4RouteSet.parse(s))
    fun Ipv4RouteSet.Prefix.has(v: Long) = v >= network && v < network + size
    check(prefix("10.2.3.4/8") == prefix("10.0.0.0/8"))
    listOf("localhost", "1.2.3", "1.2.3.+4", "256.0.0.1", "1.2.3.4/33").forEach {
        check(Ipv4RouteSet.parse(it) == null)
    }
    check(Ipv4RouteSet.complement(emptyList()) == listOf(prefix("0.0.0.0/0")))
    check(Ipv4RouteSet.complement(listOf(prefix("0.0.0.0/0"))).isEmpty())
    check(runCatching { Ipv4RouteSet.complement(listOf(prefix("10.0.0.1")), 1) }.isFailure)
    check(prefix("255.255.255.255").address().hostAddress == "255.255.255.255")

    val rng = kotlin.random.Random(482)
    repeat(200) {
        val excluded = List(25) {
            val mask = rng.nextInt(8, 33)
            Ipv4RouteSet.Prefix(rng.nextLong(1L shl mask) shl (32 - mask), mask)
        }
        val routes = Ipv4RouteSet.complement(excluded)
        routes.zipWithNext().forEach { (a, b) -> check(a.network + a.size <= b.network) }
        val addresses = excluded.flatMap { listOf(it.network - 1, it.network, it.network + it.size - 1, it.network + it.size) }
        (addresses + List(500) { rng.nextLong(1L shl 32) }).filter { it in 0 until (1L shl 32) }.forEach { address ->
            check(routes.any { it.has(address) } != excluded.any { it.has(address) })
        }
    }
    println("Android IPv4 route-set: 200 randomized exclusion cases passed")
}
