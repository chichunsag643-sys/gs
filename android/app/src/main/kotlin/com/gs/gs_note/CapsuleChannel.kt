package com.gs.gs_note

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import io.flutter.plugin.common.MethodChannel

/**
 * Time capsule notes, Android side.
 *
 * - `currentWifi`: the SSID of the Wi-Fi this phone is on. Android only
 *   reveals it with location permission and location switched on. The name
 *   is compared on the device and never sent anywhere.
 * - `schedule` / `cancel`: an alarm that posts "a time capsule opened" at
 *   the capsule's date, even if the app is closed. The notification never
 *   contains the note's text.
 */
class CapsuleChannel(private val activity: Activity) {
    private var pendingWifi: MethodChannel.Result? = null

    fun handle(method: String, args: Map<String, Any?>, result: MethodChannel.Result) {
        when (method) {
            "currentWifi" -> currentWifi(args["ask"] == true, result)
            "schedule" -> {
                schedule(activity, args["id"] as String, (args["at"] as Number).toLong())
                askNotificationPermission()
                result.success(null)
            }
            "cancel" -> {
                cancel(activity, args["id"] as String)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun hasLocation() =
        activity.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    private fun currentWifi(ask: Boolean, result: MethodChannel.Result) {
        if (hasLocation()) {
            answerWifi(result)
            return
        }
        if (!ask) {
            result.error("denied", "Location permission not granted", null)
            return
        }
        pendingWifi?.error("denied", "Superseded", null)
        pendingWifi = result
        activity.requestPermissions(
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
            LOCATION_REQUEST,
        )
    }

    /** From MainActivity.onRequestPermissionsResult. */
    fun onPermissionResult(requestCode: Int) {
        if (requestCode != LOCATION_REQUEST) return
        val r = pendingWifi ?: return
        pendingWifi = null
        if (hasLocation()) answerWifi(r) else r.error("denied", "Location permission denied", null)
    }

    private fun answerWifi(result: MethodChannel.Result) {
        val cm = activity.getSystemService(ConnectivityManager::class.java)
        val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
        if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
            result.success(null)
            return
        }
        val lm = activity.getSystemService(LocationManager::class.java)
        if (lm != null && !lm.isLocationEnabled) {
            result.error("location_off", "Location is off", null)
            return
        }
        val wm = activity.applicationContext.getSystemService(WifiManager::class.java)
        @Suppress("DEPRECATION")
        val ssid = wm?.connectionInfo?.ssid
        if (ssid == null || ssid == WifiManager.UNKNOWN_SSID || ssid.isBlank()) {
            result.success(null)
        } else {
            result.success(ssid.removeSurrounding("\""))
        }
    }

    private fun askNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            activity.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_REQUEST,
            )
        }
    }

    companion object {
        const val LOCATION_REQUEST = 4710
        const val NOTIFICATION_REQUEST = 4711

        private fun alarmIntent(context: Context, id: String): PendingIntent {
            val intent = Intent(context, CapsuleAlarmReceiver::class.java)
                .setAction("com.gs.gs_note.CAPSULE_OPEN")
                .putExtra("id", id)
            return PendingIntent.getBroadcast(
                context,
                id.hashCode(),
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        fun schedule(context: Context, id: String, atMillis: Long) {
            val am = context.getSystemService(AlarmManager::class.java) ?: return
            // Inexact is fine (may be a few minutes late in doze) and needs
            // no exact-alarm permission.
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, alarmIntent(context, id))
        }

        fun cancel(context: Context, id: String) {
            context.getSystemService(AlarmManager::class.java)?.cancel(alarmIntent(context, id))
        }
    }
}

/** Posts "a time capsule opened". Opening the app does the rest. */
class CapsuleAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra("id") ?: return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "시간 캡슐", NotificationManager.IMPORTANCE_DEFAULT)
        )
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val n = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("⏳ 시간 캡슐이 열렸어요")
            .setContentText("메모 앱을 열어 확인하세요.")
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        try {
            manager.notify(id.hashCode(), n)
        } catch (_: SecurityException) {
            // Notifications not allowed: the capsule still opens in the app.
        }
    }

    companion object {
        const val CHANNEL_ID = "time_capsule"
    }
}
