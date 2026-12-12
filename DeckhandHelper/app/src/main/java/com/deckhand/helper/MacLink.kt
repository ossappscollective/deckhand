package com.deckhand.helper

import android.content.Context
import android.net.LocalSocket
import android.net.LocalSocketAddress
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/**
 * The way to Deckhand on the Mac: Deckhand makes `adb reverse localabstract:deckhand-bridge` lead to a socket of its own, and
 * this connects to it. A request is a line of JSON (with the token Deckhand gave the helper, which another app on the
 * device does not have) and the bytes of a file or text after it; the answer is a line of JSON, and for `read` the bytes of the file.
 */
object MacLink {
    private const val SOCKET = "deckhand-bridge"
    const val NOT_RUNNING = "Deckhand is not running on the Mac, or \"Share with this Mac\" is off in its Settings"

    class Connection(private val context: Context) : Closeable {
        private val socket = LocalSocket()
        private val input: BufferedInputStream
        private val output: OutputStream

        init {
            try {
                socket.connect(LocalSocketAddress(SOCKET, LocalSocketAddress.Namespace.ABSTRACT))
            } catch (e: IOException) {
                socket.close()
                throw IOException(NOT_RUNNING, e)
            }
            socket.soTimeout = 30_000
            input = BufferedInputStream(socket.inputStream, 64 * 1024)
            output = BufferedOutputStream(socket.outputStream, 64 * 1024)
        }

        /** The bytes that follow the answer of a `read`. */
        val stream: InputStream get() = input

        /** Sends `header` and then `body` (the `size` bytes it announces), and gives the answer. */
        fun request(header: JSONObject, body: ((OutputStream) -> Unit)? = null): JSONObject {
            header.put("token", Settings(context).token ?: "")
            output.write((header.toString() + "\n").toByteArray())
            body?.invoke(output)
            output.flush()
            val line = readLine() ?: throw IOException(NOT_RUNNING)
            val reply = JSONObject(line)
            if (!reply.optBoolean("ok")) throw IOException(reply.optString("error", "Deckhand refused"))
            return reply
        }

        private fun readLine(): String? {
            val line = ByteArrayOutputStream()
            while (true) {
                val byte = input.read()
                if (byte < 0) return if (line.size() == 0) null else line.toString("UTF-8")
                if (byte == '\n'.code) return line.toString("UTF-8")
                line.write(byte)
            }
        }

        override fun close() {
            try { socket.close() } catch (_: IOException) {}
        }
    }

    /** One request on a connection of its own. */
    fun ask(context: Context, header: JSONObject): JSONObject = Connection(context).use { it.request(header) }

    /** Copies exactly `size` bytes from `source`, the way a request body has to be. */
    fun copy(source: InputStream, sink: OutputStream, size: Long) {
        val buffer = ByteArray(64 * 1024)
        var left = size
        while (left > 0) {
            val count = source.read(buffer, 0, minOf(buffer.size.toLong(), left).toInt())
            if (count < 0) throw IOException("The file ended before its ${size} bytes")
            sink.write(buffer, 0, count)
            left -= count
        }
    }
}
