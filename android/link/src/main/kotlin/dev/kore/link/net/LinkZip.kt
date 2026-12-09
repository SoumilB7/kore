package dev.kore.link.net

import java.io.ByteArrayOutputStream
import java.util.zip.DataFormatException
import java.util.zip.Deflater
import java.util.zip.Inflater

/**
 * Frame compression on the link (0.3.14, as `LinkZip.swift`): a body over [THRESHOLD] goes raw
 * DEFLATE, marked by one leading byte ([MARKER]) JSON never starts with. Negotiated: a node's
 * welcome lists [CAP]; the phone then says it reads them ([capsMessage]) and deflates its own.
 * A deflated body is read back to at most [MAX] bytes.
 */
object LinkZip {
    const val CAP = "deflate"
    const val CAPS_TYPE = "link.caps"
    const val MARKER: Byte = 0x1F
    const val THRESHOLD = 2048
    /** The most a deflated body may stand for: a whole link message ([NetFrame.MAX_MESSAGE]). */
    const val MAX = 16 shl 20

    val capsMessage: ByteArray get() = """{"caps":["deflate"],"t":"link.caps"}""".toByteArray(Charsets.UTF_8)

    class Unreadable(message: String) : Exception(message)

    /** [payload] as it goes: deflated and marked when it's over [THRESHOLD] and comes out smaller. */
    fun pack(payload: ByteArray): ByteArray {
        if (payload.size <= THRESHOLD) return payload
        val deflater = Deflater(Deflater.DEFAULT_COMPRESSION, true)
        val out = ByteArrayOutputStream(payload.size / 4 + 16)
        try {
            deflater.setInput(payload)
            deflater.finish()
            val buf = ByteArray(16 shl 10)
            while (!deflater.finished()) out.write(buf, 0, deflater.deflate(buf))
        } finally {
            deflater.end()
        }
        if (out.size() + 1 >= payload.size) return payload
        return byteArrayOf(MARKER) + out.toByteArray()
    }

    fun isPacked(frame: ByteArray): Boolean = frame.isNotEmpty() && frame[0] == MARKER

    /** A body as it was sent: a deflated one inflated (at most [max] bytes), any other as it is. */
    fun unpack(frame: ByteArray, max: Int = MAX): ByteArray {
        if (!isPacked(frame)) return frame
        val inflater = Inflater(true)
        val out = ByteArrayOutputStream(frame.size * 4)
        try {
            inflater.setInput(frame, 1, frame.size - 1)
            val buf = ByteArray(64 shl 10)
            while (!inflater.finished()) {
                val n = try { inflater.inflate(buf) } catch (e: DataFormatException) { throw Unreadable("a deflated frame the phone couldn't read") }
                if (n == 0 && (inflater.needsInput() || inflater.needsDictionary())) throw Unreadable("a deflated frame cut short")
                out.write(buf, 0, n)
                if (out.size() > max) throw Unreadable("a deflated frame over the limit")
            }
        } finally {
            inflater.end()
        }
        return out.toByteArray()
    }
}
