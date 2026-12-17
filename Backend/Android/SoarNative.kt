// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

internal object SoarNative {
    init { System.loadLibrary("lalune_soar") }

    external fun start(configJson: String, listenPort: Int): Long
    external fun port(handle: Long): Int
    external fun stop(handle: Long)
}

internal object SoarTunNative {
    init { System.loadLibrary("lalune_soar_tun") }

    external fun startTun(fd: Int, mtu: Int, socksPort: Int): Long
    external fun tunRunning(handle: Long): Boolean
    external fun stopTun(handle: Long)
}
