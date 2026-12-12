package com.deckhand.helper

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.location.Criteria
import android.location.Location
import android.location.LocationManager
import android.os.SystemClock

/**
 * Deckhand moves an emulator with this: `am broadcast -n com.deckhand.helper/.LocationReceiver -a com.deckhand.helper.SET_LOCATION
 * --ed latitude … --ed longitude …` (and `--ed altitude`, `--ed speed` in metres per second, `--ed bearing` in degrees when it
 * has them). The emulator console takes no bearing, so a navigation app would always face north; a mock provider takes the whole
 * fix. Android only lets the app chosen as the mock location app do it, which adb sets with `appops set … android:mock_location
 * allow`. `CLEAR_LOCATION` gives the provider back to the emulator. The result code is 1 when it worked.
 */
class LocationReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val manager = context.getSystemService(LocationManager::class.java)
        try {
            when (intent.action) {
                ACTION_SET -> set(manager, intent)
                ACTION_CLEAR -> manager.removeTestProvider(LocationManager.GPS_PROVIDER)
                else -> return
            }
            resultCode = 1
        } catch (error: IllegalArgumentException) {
            // nothing to clear
            resultCode = if (intent.action == ACTION_CLEAR) 1 else 2
            resultData = error.message
        } catch (error: SecurityException) {
            // not allowed to mock locations (the appops switch is off)
            resultCode = 2
            resultData = error.message
        }
    }

    private fun set(manager: LocationManager, intent: Intent) {
        val provider = LocationManager.GPS_PROVIDER
        try {
            manager.addTestProvider(provider, false, true, false, false, true, true, true, Criteria.POWER_LOW, Criteria.ACCURACY_FINE)
        } catch (_: IllegalArgumentException) {
            // already added by an earlier fix
        }
        manager.setTestProviderEnabled(provider, true)
        val location = Location(provider)
        location.latitude = intent.getDoubleExtra("latitude", 0.0)
        location.longitude = intent.getDoubleExtra("longitude", 0.0)
        if (intent.hasExtra("altitude")) location.altitude = intent.getDoubleExtra("altitude", 0.0)
        if (intent.hasExtra("speed")) location.speed = intent.getDoubleExtra("speed", 0.0).toFloat()
        if (intent.hasExtra("bearing")) location.bearing = intent.getDoubleExtra("bearing", 0.0).toFloat()
        location.accuracy = 5f
        location.time = System.currentTimeMillis()
        location.elapsedRealtimeNanos = SystemClock.elapsedRealtimeNanos()
        manager.setTestProviderLocation(provider, location)
    }

    companion object {
        const val ACTION_SET = "com.deckhand.helper.SET_LOCATION"
        const val ACTION_CLEAR = "com.deckhand.helper.CLEAR_LOCATION"
    }
}
