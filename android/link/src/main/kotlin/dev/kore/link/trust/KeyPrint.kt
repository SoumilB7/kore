package dev.kore.link.trust

import java.security.MessageDigest

/**
 * An identity key as people compare it by eye (KoreTrust's `KeyPrint`): the first 12 hex digits
 * of the SHA-256 of its SPKI DER, in groups of four ("a1b2 c3d4 e5f6"). The Mac's Allow card
 * shows the same for this phone's key.
 */
object KeyPrint {
    fun groups(spki: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(spki).joinToString("") { "%02x".format(it) }.take(12).chunked(4).joinToString(" ")
}
