package dev.brahma.udyoga

import android.Manifest.permission.ACCESS_COARSE_LOCATION
import android.Manifest.permission.ACCESS_FINE_LOCATION
import android.annotation.SuppressLint
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** A foreground, user-requested fix. Never read a stored last-known location. */
internal class CommuteLocation(private val activity: FragmentActivity) {
    private val handler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var reply: MethodChannel.Result? = null
    private var listener: LocationListener? = null
    private var awaitingPermission = false
    private val deadline = Runnable { finish("timeout") }

    private val permission = activity.registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        awaitingPermission = false
        if (reply != null) locate()
    }

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "dev.brahma.udyoga/commute_location").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "current" -> request(result)
                    "cancel" -> {
                        cancel()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun detach() {
        cancel()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    fun cancel() = finish("cancelled")

    private fun allowed(name: String) =
        activity.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED

    private fun foreground() = activity.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)

    private fun request(result: MethodChannel.Result) {
        if (reply != null || awaitingPermission || !foreground()) {
            result.error("busy", null, null)
            return
        }
        reply = result
        if (allowed(ACCESS_COARSE_LOCATION) || allowed(ACCESS_FINE_LOCATION)) {
            locate()
            return
        }
        try {
            awaitingPermission = true
            permission.launch(arrayOf(ACCESS_COARSE_LOCATION, ACCESS_FINE_LOCATION))
        } catch (_: RuntimeException) {
            awaitingPermission = false
            finish("denied")
        }
    }

    @SuppressLint("MissingPermission") // Permission is checked again after the system prompt.
    private fun locate() {
        if (!foreground()) return cancel()
        val fine = allowed(ACCESS_FINE_LOCATION)
        if (!fine && !allowed(ACCESS_COARSE_LOCATION)) return finish("denied")
        val manager = activity.getSystemService(LocationManager::class.java) ?: return finish("unavailable")
        val providers = mutableSetOf(LocationManager.NETWORK_PROVIDER)
        if (fine) providers.add(LocationManager.GPS_PROVIDER)
        val callback = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                if (listener !== this) return
                if (!foreground()) return cancel()
                val age = SystemClock.elapsedRealtimeNanos() - location.elapsedRealtimeNanos
                if (age !in 0L..30_000_000_000L) return
                finish(null, mapOf(
                    "lat" to location.latitude,
                    "lon" to location.longitude,
                    "accuracy" to if (location.hasAccuracy()) location.accuracy.toDouble() else null,
                    "approximate" to !fine,
                ))
            }

            override fun onProviderDisabled(provider: String) {
                if (listener === this && providers.remove(provider) && providers.isEmpty()) finish("disabled")
            }

            override fun onProviderEnabled(provider: String) {}
            @Deprecated("Required for Android 7–9")
            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
        }
        listener = callback
        for (provider in providers.toList()) {
            try {
                if (manager.isProviderEnabled(provider)) {
                    manager.requestLocationUpdates(provider, 0L, 0f, callback, Looper.getMainLooper())
                } else {
                    providers.remove(provider)
                }
            } catch (_: SecurityException) {
                return finish("denied")
            } catch (_: RuntimeException) {
                providers.remove(provider)
            }
        }
        if (providers.isEmpty()) return finish("disabled")
        handler.postDelayed(deadline, 20_000L)
    }

    private fun finish(error: String?, point: Map<String, Any?>? = null) {
        val result = reply ?: return
        reply = null
        handler.removeCallbacks(deadline)
        val callback = listener
        listener = null
        if (callback != null) {
            try {
                activity.getSystemService(LocationManager::class.java)?.removeUpdates(callback)
            } catch (_: RuntimeException) {
                // A just-revoked permission can prevent cleanup. Late callbacks are ignored.
            }
        }
        if (error == null) result.success(point) else result.error(error, null, null)
    }
}
