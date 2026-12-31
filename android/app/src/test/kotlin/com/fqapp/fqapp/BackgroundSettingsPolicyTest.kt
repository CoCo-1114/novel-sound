package com.fqapp.fqapp

import org.junit.Assert.*
import org.junit.Test
import com.fqapp.fqapp.BackgroundSettingsDestination.*

class BackgroundSettingsPolicyTest {
    @Test fun disabledAppNotificationsOrMissingChannelOpenAppNotifications() {
        assertEquals(listOf(NOTIFICATIONS, APP), backgroundSettingsDestinations("notifications", 33, false, true))
        assertEquals(listOf(NOTIFICATIONS, APP), backgroundSettingsDestinations("notifications", 33, true, false))
        assertEquals(listOf(CHANNEL, NOTIFICATIONS, APP), backgroundSettingsDestinations("notifications", 33, true, true))
    }
    @Test fun legacyAndroidOnlyUsesSupportedSettings() {
        assertEquals(listOf(APP), backgroundSettingsDestinations("notifications", 25, true, true))
        assertEquals(listOf(APP), backgroundSettingsDestinations("battery", 22, true, true))
        assertEquals(listOf(BATTERY, APP), backgroundSettingsDestinations("battery", 23, true, true))
    }
    @Test fun missingVendorSettingsFallBackAndStopAfterSuccess() {
        val attempted = mutableListOf<BackgroundSettingsDestination>()
        assertTrue(launchFirstAvailable(listOf(CHANNEL, NOTIFICATIONS, APP)) {
            attempted.add(it)
            it == NOTIFICATIONS
        })
        assertEquals(listOf(CHANNEL, NOTIFICATIONS), attempted)
    }
    @Test fun totalFailureIsReported() {
        assertFalse(launchFirstAvailable(listOf(BATTERY, APP)) { false })
    }
}
