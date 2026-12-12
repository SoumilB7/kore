package dev.kore.link.trust

import java.security.MessageDigest

object KeyPrint {
    fun groups(spki: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(spki).joinToString("") { "%02x".format(it) }.take(12).chunked(4).joinToString(" ")
}
