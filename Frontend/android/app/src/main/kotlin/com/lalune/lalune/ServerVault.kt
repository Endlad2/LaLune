// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal object ServerVault {
    private const val ALIAS = "lalune_saved_servers_v1"
    private const val IV_BYTES = 12

    private fun file(context: Context) =
        AtomicFile(File(context.noBackupFilesDir, "saved-servers.enc"))

    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(
                ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }

    @Synchronized
    fun read(context: Context): String {
        val file = file(context)
        if (!file.baseFile.exists()) return "[]"
        val data = file.readFully()
        require(data.size > IV_BYTES + 16)
        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, data, 0, IV_BYTES))
            doFinal(data, IV_BYTES, data.size - IV_BYTES).toString(Charsets.UTF_8)
        }
    }

    @Synchronized
    fun write(context: Context, json: String) {
        require(json.length <= 262144)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        require(cipher.iv.size == IV_BYTES)
        val data = cipher.iv + cipher.doFinal(json.toByteArray(Charsets.UTF_8))
        val file = file(context)
        val stream = file.startWrite()
        try {
            stream.write(data)
            file.finishWrite(stream)
        } catch (error: Exception) {
            file.failWrite(stream)
            throw error
        }
    }
}
