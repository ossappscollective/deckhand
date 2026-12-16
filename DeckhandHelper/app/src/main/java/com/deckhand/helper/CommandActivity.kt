package com.deckhand.helper

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Bundle

/**
 * The way Deckhand drives the helper over adb without the screen noticing:
 * `am start -n com.deckhand.helper/.CommandActivity --es command watch --es host 127.0.0.1 --ei port 8899`
 * (`unwatch` turns it off; `start` and `stop` bring the VPN up or down once, without watching).
 *
 * It has no window and is gone before it is drawn, where [MainActivity] flashed on the phone each time. A command that needs the
 * person (the system's VPN consent has not been given) is handed to [MainActivity], which asks.
 */
class CommandActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        run(intent)
        finish()
    }

    private fun run(intent: Intent) {
        val settings = Settings(this)
        val address = intent.getStringExtra("host") ?: settings.host
        val number = intent.getIntExtra("port", settings.port)
        when (intent.getStringExtra("command")) {
            "watch" -> {
                if (needsConsent(intent)) return
                settings.save(address, number)
                settings.automatic = true
                startForegroundService(Intent(this, WatchService::class.java))
            }
            "unwatch" -> {
                settings.automatic = false
                startService(Intent(this, WatchService::class.java).putExtra("stop", true))
            }
            "start" -> {
                if (needsConsent(intent)) return
                settings.save(address, number)
                startService(Intent(this, ProxyVpnService::class.java))
            }
            "stop" -> startService(Intent(this, ProxyVpnService::class.java).putExtra("stop", true))
        }
    }

    /** True when the VPN has not been allowed yet: the screen is needed, and [MainActivity] takes the command. */
    private fun needsConsent(intent: Intent): Boolean {
        if (VpnService.prepare(this) == null) return false
        startActivity(Intent(this, MainActivity::class.java).putExtras(intent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return true
    }
}
