package com.fqapp.fqapp

internal enum class BackgroundSettingsDestination { BATTERY, CHANNEL, NOTIFICATIONS, APP }

internal fun backgroundSettingsDestinations(
    target: String, sdk: Int, notificationsEnabled: Boolean, channelExists: Boolean
): List<BackgroundSettingsDestination> = buildList {
    if (target == "battery" && sdk >= 23) add(BackgroundSettingsDestination.BATTERY)
    if (target == "notifications" && sdk >= 26) {
        if (notificationsEnabled && channelExists) add(BackgroundSettingsDestination.CHANNEL)
        add(BackgroundSettingsDestination.NOTIFICATIONS)
    }
    add(BackgroundSettingsDestination.APP)
}

internal fun <T> launchFirstAvailable(candidates: List<T>, launch: (T) -> Boolean): Boolean =
    candidates.any(launch)
