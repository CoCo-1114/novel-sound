package com.fqapp.fqapp

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat

/** Read-only checks. Settings are opened only after an explicit user action. */
internal object BackgroundPlaybackDiagnostics {
    fun status(context: Context): Map<String, Any?> {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelEnabled = if (Build.VERSION.SDK_INT >= 26) {
            manager.getNotificationChannel(ListenKeepAliveService.CHANNEL_ID)?.importance
                ?.let { it != NotificationManager.IMPORTANCE_NONE }
        } else null
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        return mapOf(
            "notificationsEnabled" to NotificationManagerCompat.from(context).areNotificationsEnabled(),
            // null means the playback channel has not been created yet.
            "channelEnabled" to channelEnabled,
            "channelSupported" to (Build.VERSION.SDK_INT >= 26),
            "batteryExempt" to if (Build.VERSION.SDK_INT >= 23)
                power.isIgnoringBatteryOptimizations(context.packageName) else true
        )
    }

    fun open(context: Context, target: String): Boolean {
        val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${context.packageName}"))
        val channelExists = Build.VERSION.SDK_INT >= 26 &&
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .getNotificationChannel(ListenKeepAliveService.CHANNEL_ID) != null
        val destinations = backgroundSettingsDestinations(
            target, Build.VERSION.SDK_INT,
            NotificationManagerCompat.from(context).areNotificationsEnabled(), channelExists
        )
        val intents = destinations.map { destination ->
            when (destination) {
                BackgroundSettingsDestination.BATTERY -> Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                BackgroundSettingsDestination.CHANNEL -> Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                    .putExtra(Settings.EXTRA_CHANNEL_ID, ListenKeepAliveService.CHANNEL_ID)
                BackgroundSettingsDestination.NOTIFICATIONS -> Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                BackgroundSettingsDestination.APP -> details
            }
        }
        return launchFirstAvailable(intents) { intent ->
            try {
                context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                true
            } catch (_: android.content.ActivityNotFoundException) {
                false
            } catch (_: SecurityException) {
                false
            }
        }
    }
}
