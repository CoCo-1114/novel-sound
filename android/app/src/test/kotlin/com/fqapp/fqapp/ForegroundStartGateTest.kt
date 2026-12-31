package com.fqapp.fqapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ForegroundStartGateTest {
    private val timers = mutableListOf<Runnable>()
    private val cancelled = mutableListOf<Runnable>()
    private val replies = mutableListOf<String?>()
    private val gate = ForegroundStartGate(
        schedule = { task, delay -> assertEquals(10_000L, delay); timers.add(task) },
        cancelTimer = { cancelled.add(it) }
    )

    @Test fun submittedIsNotReadyAndAcknowledgmentSettlesOnce() {
        val id = gate.begin("a", replies::add)
        assertTrue(replies.isEmpty())
        assertTrue(gate.accepts(id, "a"))
        gate.finish(id)
        gate.finish(id)
        timers.last().run()
        assertEquals(listOf<String?>(null), replies)
        assertEquals(1, cancelled.size)
    }

    @Test fun expiryRejectsLateServiceStartAndLateAcknowledgment() {
        val id = gate.begin("a", replies::add)
        timers.last().run()
        assertFalse(gate.accepts(id, "a"))
        gate.finish(id)
        assertEquals(listOf("FOREGROUND_SERVICE_TIMEOUT"), replies)
    }

    @Test fun replacementAndStaleStopCannotAffectNewOwner() {
        val old = gate.begin("a", replies::add)
        val current = gate.begin("b", replies::add)
        assertFalse(gate.accepts(old, "a"))
        assertFalse(gate.clear("a"))
        assertTrue(gate.accepts(current, "b"))
        gate.finish(old)
        gate.finish(current)
        assertEquals(listOf("FOREGROUND_SERVICE_CANCELLED", null), replies)
    }

    @Test fun stopAndDestroyRetirePendingReceipts() {
        val first = gate.begin("a", replies::add)
        gate.clear("a")
        val second = gate.begin("a", replies::add)
        gate.clear()
        assertFalse(gate.accepts(first, "a"))
        assertFalse(gate.accepts(second, "a"))
        assertEquals(listOf("FOREGROUND_SERVICE_CANCELLED", "FOREGROUND_SERVICE_CANCELLED"), replies)
    }

    @Test fun serviceFailureDoesNotBecomeSuccessfulLater() {
        val id = gate.begin("a", replies::add)
        gate.finish(id, "FOREGROUND_SERVICE_FAILED")
        gate.finish(id)
        assertFalse(gate.accepts(id, "a"))
        assertEquals(listOf("FOREGROUND_SERVICE_FAILED"), replies)
    }

    @Test fun delayedMainThreadCannotAdmitAnExpiredStartBeforeItsTimerRuns() {
        var elapsed = 0L
        val delayed = ForegroundStartGate({ _, _ -> }, {}, { elapsed })
        val id = delayed.begin("a", replies::add)
        elapsed = 10_001
        assertFalse(delayed.accepts(id, "a"))
        delayed.finish(id)
        assertEquals(listOf("FOREGROUND_SERVICE_TIMEOUT"), replies)
    }

}
