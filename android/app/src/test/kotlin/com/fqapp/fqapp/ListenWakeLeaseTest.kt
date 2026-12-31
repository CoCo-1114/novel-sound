package com.fqapp.fqapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class ListenWakeLeaseTest {
    private var held = false
    private var deadline = 0L
    private val tasks = mutableListOf<Runnable>()
    private val cancelled = mutableListOf<Runnable>()
    private val lease = ListenWakeLease(
        acquire = { held = true; deadline = it },
        release = { held = false },
        schedule = { task, delay -> assertEquals(deadline, delay); tasks.add(task) },
        cancel = { cancelled.add(it) }
    )

    @Test fun loadingSegmentAndChapterTransitionsStayProtected() {
        repeat(4) {
            lease.update(true) // Intent remains true even with no active decoder.
            assertTrue(held)
            assertEquals(1_800_000L, deadline)
        }
        tasks.dropLast(1).forEach { it.run(); assertTrue(held) }
        tasks.last().run()
        assertFalse(held)
    }

    @Test fun pauseFailureAndCompletionReleaseAndCancelExpiry() {
        repeat(3) {
            lease.update(true)
            val task = tasks.last()
            lease.update(false)
            assertFalse(held)
            assertTrue(cancelled.contains(task))
            task.run()
            assertFalse(held)
        }
    }

    @Test fun stopDestroyAndLateTimeoutCannotReleaseReplacement() {
        lease.update(true)
        val stale = tasks.last()
        lease.clear()
        lease.clear()
        assertFalse(held)
        lease.update(true)
        stale.run()
        assertTrue(held)
        lease.clear()
        assertFalse(held)
    }

    @Test fun partialAcquisitionFailureReleasesResources() {
        val failing = ListenWakeLease(
            acquire = { held = true; throw IllegalStateException("failed") },
            release = { held = false },
            schedule = { _, _ -> fail("must not schedule") },
            cancel = {}
        )
        try {
            failing.update(true)
            fail("must propagate")
        } catch (_: IllegalStateException) {
            assertFalse(held)
        }
    }
}
