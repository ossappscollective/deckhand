package com.deckhand.helper

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Deckhand gives the helper the token its requests have to carry: `am broadcast -n com.deckhand.helper/.ConfigureReceiver
 * -a com.deckhand.helper.CONFIGURE --es token …`. The receiver asks for the DUMP permission, which adb has and apps do not.
 */
class ConfigureReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val token = intent.getStringExtra("token") ?: return
        Settings(context).token = token
        resultCode = 1
    }
}
