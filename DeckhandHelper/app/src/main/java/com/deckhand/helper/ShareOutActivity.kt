package com.deckhand.helper

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.widget.Toast

/**
 * Shares several files of the Download folder to an app the way another app's Share button does (`ACTION_SEND_MULTIPLE`), so an
 * app that takes a list of files can be tried. `am start` cannot carry a list of addresses, so Deckhand pushes the files and asks
 * the helper to send them:
 * `am start -n com.deckhand.helper/.ShareOutActivity --es files 'a.png\nb.pdf' --es mime image/png --es mimes 'image/png\napplication/pdf' [--es app com.example]`
 * With no `app` the system's own picker opens. The files are handed over as the addresses of [ShareOutProvider], with
 * permission to read them. It has no window. Only adb can start it (the `DUMP` permission of the manifest).
 */
class ShareOutActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            share()
        } catch (e: ActivityNotFoundException) {
            val app = intent.getStringExtra("app")
            toast(if (app.isNullOrEmpty()) "No app takes shared files" else "$app takes no shared files")
        } catch (e: Exception) {
            toast("Not shared: ${e.message ?: e.javaClass.simpleName}")
        }
        finish()
    }

    private fun share() {
        val names = intent.getStringExtra("files")?.split('\n')?.filter { it.isNotEmpty() }.orEmpty()
        if (names.isEmpty()) return toast("No file to share")
        if (!Environment.isExternalStorageManager()) return toast("The helper may not read files: allow it in the app's settings")
        val types = intent.getStringExtra("mimes")?.split('\n').orEmpty()
        val uris = names.mapIndexed { index, name -> ShareOutProvider.uri(name, types.getOrNull(index)) }
        val send = Intent(if (uris.size == 1) Intent.ACTION_SEND else Intent.ACTION_SEND_MULTIPLE)
            .setType(intent.getStringExtra("mime") ?: "*/*")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        if (uris.size == 1) send.putExtra(Intent.EXTRA_STREAM, uris[0])
        else send.putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList<Uri>(uris))
        // the clip is what the system reads the permission from, and what the picker passes on to the app that is chosen; made with the
        // resolver, it carries the type of each file, which an app that reads the clip's description looks at
        send.clipData = ClipData.newUri(contentResolver, null, uris[0])
            .also { clip -> uris.drop(1).forEach { clip.addItem(contentResolver, ClipData.Item(it)) } }
        val app = intent.getStringExtra("app")
        if (app.isNullOrEmpty()) {
            startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } else {
            startActivity(send.setPackage(app).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }
    }

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_LONG).show()
}
