package com.deckhand.helper

import android.database.Cursor
import android.database.MatrixCursor
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.ConcurrentHashMap

/**
 * The folders of the Mac that Deckhand shares, in the file picker of every app (Files, and the "Open" and "Attach" of any
 * app) under "Deckhand". Read-only. A document id is its path in the shared folders (`/Downloads/photo.png`); what is listed,
 * and the bytes of a file when an app opens it, come from Deckhand over [MacLink]. A file is kept here after it was opened, and
 * fetched again when it changes on the Mac.
 */
class FilesProvider : DocumentsProvider() {
    private val known = ConcurrentHashMap<String, JSONObject>()

    override fun onCreate() = true

    override fun queryRoots(projection: Array<String>?): Cursor {
        val cursor = MatrixCursor(projection ?: ROOT_COLUMNS)
        val row = cursor.newRow()
        for (column in cursor.columnNames) {
            row.add(column, when (column) {
                Root.COLUMN_ROOT_ID -> "mac"
                Root.COLUMN_DOCUMENT_ID -> "/"
                Root.COLUMN_TITLE -> "Deckhand"
                Root.COLUMN_SUMMARY -> "Folders of your Mac"
                Root.COLUMN_ICON -> R.mipmap.ic_launcher
                Root.COLUMN_FLAGS -> Root.FLAG_LOCAL_ONLY or Root.FLAG_SUPPORTS_IS_CHILD
                else -> null
            })
        }
        return cursor
    }

    override fun queryDocument(documentId: String, projection: Array<String>?): Cursor {
        val cursor = MatrixCursor(projection ?: DOCUMENT_COLUMNS)
        try {
            add(cursor, documentId, entry(documentId))
        } catch (e: java.io.IOException) {
            throw FileNotFoundException(e.message)
        }
        return cursor
    }

    override fun queryChildDocuments(parentDocumentId: String, projection: Array<String>?, sortOrder: String?): Cursor {
        val cursor = MatrixCursor(projection ?: DOCUMENT_COLUMNS)
        try {
            val entries = MacLink.ask(context!!, JSONObject().put("op", "list").put("path", parentDocumentId)).getJSONArray("entries")
            for (index in 0 until entries.length()) {
                val entry = entries.getJSONObject(index)
                val id = child(parentDocumentId, entry.getString("name"))
                known[id] = entry
                add(cursor, id, entry)
            }
            if (entries.length() == 0 && parentDocumentId == "/") {
                cursor.setExtras(Bundle().apply { putString(DocumentsContract.EXTRA_INFO, "No folder is shared: add some in Deckhand's Settings, under Share") })
            }
        } catch (e: Exception) {
            // the picker shows this where the files would be
            cursor.setExtras(Bundle().apply { putString(DocumentsContract.EXTRA_ERROR, e.message ?: "Deckhand did not answer") })
        }
        return cursor
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean =
        documentId == parentDocumentId || documentId.startsWith(if (parentDocumentId == "/") "/" else "$parentDocumentId/")

    override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("The Mac's folders are read-only")
        try {
            val entry = entry(documentId)
            if (entry.optBoolean("dir")) throw FileNotFoundException("$documentId is a folder")
            val directory = File(context!!.cacheDir, "mac").apply { mkdirs() }
            // named by what the file was when it was fetched, so a changed file is fetched again
            val key = Integer.toHexString(documentId.hashCode())
            val file = File(directory, "$key-${entry.optLong("modified")}-${entry.optLong("size")}")
            if (!file.exists()) {
                forget(directory)
                fetch(documentId, file)
            }
            return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        } catch (e: java.io.IOException) {
            throw FileNotFoundException(e.message)
        }
    }

    private fun fetch(documentId: String, target: File) {
        val partial = File(target.parentFile, target.name + ".part")
        try {
            MacLink.Connection(context!!).use { link ->
                val reply = link.request(JSONObject().put("op", "read").put("path", documentId))
                partial.outputStream().use { MacLink.copy(link.stream, it, reply.getLong("size")) }
            }
            if (!partial.renameTo(target)) throw java.io.IOException("Cannot keep a copy of $documentId")
        } finally {
            partial.delete()
        }
    }

    /** Copies older than a day are not worth keeping. */
    private fun forget(directory: File) {
        val limit = System.currentTimeMillis() - 24 * 60 * 60 * 1000
        directory.listFiles()?.filter { it.lastModified() < limit }?.forEach { it.delete() }
    }

    private fun entry(documentId: String): JSONObject {
        if (documentId == "/") return JSONObject().put("name", "Deckhand").put("dir", true).put("size", 0).put("modified", 0)
            .put("type", Document.MIME_TYPE_DIR)
        // a list of the folder it is in has just told this
        known[documentId]?.let { return it }
        return MacLink.ask(context!!, JSONObject().put("op", "stat").put("path", documentId)).getJSONObject("entry").also { known[documentId] = it }
    }

    private fun child(parent: String, name: String) = if (parent == "/") "/$name" else "$parent/$name"

    private fun add(cursor: MatrixCursor, id: String, entry: JSONObject) {
        val directory = entry.optBoolean("dir")
        val row = cursor.newRow()
        for (column in cursor.columnNames) {
            row.add(column, when (column) {
                Document.COLUMN_DOCUMENT_ID -> id
                Document.COLUMN_DISPLAY_NAME -> entry.optString("name")
                Document.COLUMN_MIME_TYPE -> if (directory) Document.MIME_TYPE_DIR else entry.optString("type", "application/octet-stream")
                Document.COLUMN_SIZE -> if (directory) null else entry.optLong("size")
                Document.COLUMN_LAST_MODIFIED -> entry.optLong("modified").takeIf { it > 0 }
                Document.COLUMN_FLAGS -> 0
                else -> null
            })
        }
    }

    private companion object {
        val ROOT_COLUMNS = arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID, Root.COLUMN_TITLE, Root.COLUMN_SUMMARY, Root.COLUMN_ICON, Root.COLUMN_FLAGS)
        val DOCUMENT_COLUMNS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE,
            Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS)
    }
}
