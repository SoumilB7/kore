package dev.kore.phone.ui

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.util.LruCache
import dev.kore.link.node.NodeClient
import java.nio.ByteBuffer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

object Thumbs {
    private const val SIDE = 320
    private const val MAX_PIXELS = 100_000_000L
    const val MAX_BYTES = 4 * 1024 * 1024
    private val cache = object : LruCache<String, Bitmap>(16 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }
    private val asked = HashSet<String>()

    fun get(ref: String): Bitmap? = cache.get(ref)

    fun fetch(scope: CoroutineScope, link: NodeClient, chatId: String, ref: String, ready: () -> Unit) {
        synchronized(asked) { if (!asked.add(ref)) return }
        scope.launch {
            val bytes = link.blobGet(chatId, ref, "thumb", MAX_BYTES) ?: return@launch
            val bitmap = decode(bytes) ?: return@launch
            cache.put(ref, bitmap)
            ready()
        }
    }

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
