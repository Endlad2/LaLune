// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import androidx.annotation.Keep
import java.io.IOException

/** Process-wide native localhost resolver. Invoke from a worker thread. */
@Keep
internal object LaluneDns {
    private val loaded by lazy {
        runCatching { System.loadLibrary("lalune_dns") }
    }

    val available: Boolean get() = loaded.isSuccess

    /** Returns "READY <mode> 127.0.0.1:<port>" after verifying the upstream. */
    @Throws(IOException::class)
    fun start(args: Array<String>): String {
        loaded.getOrElse { throw IOException("The LaLune DNS library is unavailable", it) }
        return nativeStart(args)
    }

    fun stop() {
        if (loaded.isSuccess) nativeStop()
    }

    @JvmStatic private external fun nativeStart(args: Array<String>): String
    @JvmStatic private external fun nativeStop()
}
