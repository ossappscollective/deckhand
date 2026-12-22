package com.deckhand.helper

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException

/**
 * The files of the Download folder that [ShareOutActivity] shares, as addresses another app can open
 * (`content://com.deckhand.helper.shareout/<name>`). Read-only, and only for an app that was given permission with the share.
 */
class ShareOutProvider : ContentProvider() {
    override fun onCreate() = true

    private fun file(uri: Uri): File {
        val directory = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).canonicalFile
        val name = uri.pathSegments.singleOrNull() ?: throw FileNotFoundException(uri.toString())
        val file = File(directory, name).canonicalFile
        if (file.parentFile != directory) throw FileNotFoundException(uri.toString())
        return file
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Read-only")
        return ParcelFileDescriptor.open(file(uri), ParcelFileDescriptor.MODE_READ_ONLY)
    }

    /** The type Deckhand gave in the address, then the one of the extension, and only then anything. */
    override fun getType(uri: Uri): String? {
        uri.getQueryParameter(TYPE)?.takeIf { TYPE_PATTERN.matches(it) }?.let { return it }
        // not getFileExtensionFromUrl: it finds none in a name with an accent or a character it does not know
        val extension = (uri.lastPathSegment ?: return null).substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
    }

    override fun query(uri: Uri, projection: Array<String>?, selection: String?, args: Array<String>?, order: String?): Cursor {
        val file = file(uri)
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(columns)
        cursor.addRow(columns.map { column ->
            when (column) {
                OpenableColumns.DISPLAY_NAME -> file.name
                OpenableColumns.SIZE -> file.length()
                else -> null
            }
        })
        return cursor
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, args: Array<String>?): Int = throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<String>?): Int =
        throw UnsupportedOperationException()

    companion object {
        const val AUTHORITY = "com.deckhand.helper.shareout"

        private const val TYPE = "type"
        private val TYPE_PATTERN = Regex("[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+")

        /** The address of a file of Download, with its [type] when Deckhand knows it. */
        fun uri(name: String, type: String? = null): Uri =
            Uri.Builder().scheme("content").authority(AUTHORITY).appendPath(name)
                .apply { if (!type.isNullOrEmpty()) appendQueryParameter(TYPE, type) }.build()
    }
}
