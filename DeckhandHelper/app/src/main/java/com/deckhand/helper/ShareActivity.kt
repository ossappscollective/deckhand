package com.deckhand.helper

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import android.widget.Toast
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * Deckhand in the share sheet of every app: what is shared to it goes to the Mac, where Deckhand copies text to the clipboard
 * and saves files in its folder. The transfer happens here, in an activity with no screen, because Android only lets the
 * receiver of a share read its files while the activity lives.
 */
class ShareActivity : Activity() {
    @Volatile private var cancelled = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val streams = streams(intent)
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        if (streams.isEmpty() && text.isNullOrEmpty()) {
            toast("Nothing to send to the Mac", long = true)
            finish()
            return
        }
        if (streams.isNotEmpty()) toast(if (streams.size == 1) "Sending to Deckhand…" else "Sending ${streams.size} files to Deckhand…")
        Thread {
            val message = try {
                if (streams.isNotEmpty()) sendFiles(streams) else sendText(text!!)
            } catch (e: Exception) {
                "Not sent: ${e.message ?: e.javaClass.simpleName}"
            }
            runOnUiThread {
                toast(message, long = true)
                finish()
            }
        }.start()
    }

    override fun onDestroy() {
        cancelled = true
        super.onDestroy()
    }

    private fun sendText(text: String): String {
        val bytes = text.toByteArray()
        return MacLink.Connection(this).use { link ->
            link.request(JSONObject().put("op", "text").put("size", bytes.size)) { it.write(bytes) }.optString("message", "Sent to Deckhand")
        }
    }

    private fun sendFiles(uris: List<Uri>): String {
        var last = "Sent to Deckhand"
        for (uri in uris) {
            if (cancelled) throw IOException("cancelled")
            last = sendFile(uri)
        }
        return if (uris.size == 1) last else "Sent ${uris.size} files to the Mac"
    }

    private fun sendFile(uri: Uri): String {
        val name = displayName(uri)
        var size = querySize(uri)
        // a source that does not know its size is copied aside first: the Mac needs the number before the bytes
        var staged: File? = null
        try {
            if (size < 0) {
                staged = File(cacheDir, "outbox-${UUID.randomUUID()}")
                contentResolver.openInputStream(uri)!!.use { input -> staged.outputStream().use { input.copyTo(it) } }
                size = staged.length()
            }
            return MacLink.Connection(this).use { link ->
                val source = staged?.inputStream() ?: contentResolver.openInputStream(uri) ?: throw IOException("Cannot read $name")
                source.use { input ->
                    link.request(JSONObject().put("op", "file").put("name", name).put("size", size)) { MacLink.copy(input, it, size) }
                        .optString("message", "Sent $name to the Mac")
                }
            }
        } finally {
            staged?.delete()
        }
    }

    private fun streams(intent: Intent): List<Uri> {
        val found = mutableListOf<Uri>()
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            val list = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else @Suppress("DEPRECATION") intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            if (list != null) found += list
        } else {
            val one = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else @Suppress("DEPRECATION") intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            if (one != null) found += one
        }
        // some apps put the files only in the clip
        if (found.isEmpty()) {
            val clip = intent.clipData
            if (clip != null) for (index in 0 until clip.itemCount) clip.getItemAt(index).uri?.let { found += it }
        }
        if (found.isEmpty()) intent.data?.let { found += it }
        return found
    }

    private fun displayName(uri: Uri): String {
        var name: String? = null
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) name = it.getString(0)
            }
        } catch (_: Exception) {}
        val base = name ?: uri.lastPathSegment ?: "Shared file"
        if (base.contains('.')) return base
        val extension = contentResolver.getType(uri)?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }
        return if (extension != null) "$base.$extension" else base
    }

    private fun querySize(uri: Uri): Long {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
                if (it.moveToFirst() && !it.isNull(0)) return it.getLong(0)
            }
        } catch (_: Exception) {}
        return -1
    }

    private fun toast(message: String, long: Boolean = false) {
        Toast.makeText(applicationContext, message, if (long) Toast.LENGTH_LONG else Toast.LENGTH_SHORT).show()
    }
}
