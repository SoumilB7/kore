package dev.kore.phone.ui

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.util.LruCache
import dev.kore.link.node.NodeClient
import java.nio.ByteBuffer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * Attachment thumbnails from a device (`blob.get`), fetched once each when first shown, kept in memory only.
 * Each is decoded at most [SIDE] px a side whatever the picture says it is (a 400 KB PNG can say 30000 × 30000),
 * and the cache is bounded by the bitmaps' bytes, not their count.
 */
object Thumbs {
    private const val SIDE = 320
    /** The largest picture a thumbnail is decoded from, in pixels; past it there is no thumbnail. */
    private const val MAX_PIXELS = 100_000_000L
    /** What a device sends as a thumbnail at most (a box without ImageIO sends a small image whole). */
    const val MAX_BYTES = 4 * 1024 * 1024
    private val cache = object : LruCache<String, Bitmap>(16 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }
    private val asked = HashSet<String>()

    fun get(ref: String): Bitmap? = cache.get(ref)

    /** Fetches [ref] unless it was asked for already; [ready] runs on the caller's thread hop when it lands. */
    fun fetch(scope: CoroutineScope, link: NodeClient, chatId: String, ref: String, ready: () -> Unit) {
        synchronized(asked) { if (!asked.add(ref)) return }
        scope.launch {
            val bytes = link.blobGet(chatId, ref, "thumb", MAX_BYTES) ?: return@launch
            val bitmap = decode(bytes) ?: return@launch
            cache.put(ref, bitmap)
            ready()
        }
    }

    /** [bytes] decoded at most [SIDE] px a side; null when it isn't a picture or says it's past [MAX_PIXELS]. */
    fun decode(bytes: ByteArray): Bitmap? = try {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
            val w = info.size.width
            val h = info.size.height
            if (w.toLong() * h.toLong() > MAX_PIXELS) throw IllegalArgumentException("too many pixels")
            val scale = minOf(1.0, SIDE.toDouble() / maxOf(w, h, 1))
            decoder.setTargetSize((w * scale).toInt().coerceAtLeast(1), (h * scale).toInt().coerceAtLeast(1))
        }
    } catch (_: Exception) {
        null
    }
}
