package com.fqapp.fqapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LegadoCacheTest {
    private val snapshot = mapOf(
        "session" to "a",
        "running" to 1,
        "paused" to 0,
        "completed" to 29,
        "total" to 30,
        "title" to "山河录",
    )
    private val controls = LegadoCacheControls()
    private val active = LegadoCacheProgress.parse(snapshot)!!

    @Test
    fun countsUseTheSameFloorAsTheCacheSheet() {
        assertEquals(96, active.percent)
        assertEquals(100, LegadoCacheProgress.parse(snapshot + ("completed" to 31))!!.percent)
        assertEquals(0, LegadoCacheProgress.parse(snapshot + ("total" to 0))!!.percent)
        assertEquals(99, active.copy(total = Int.MAX_VALUE, completed = Int.MAX_VALUE - 1).percent)
        assertNull(LegadoCacheProgress.parse(snapshot - "paused"))
        assertNull(LegadoCacheProgress.parse(snapshot + ("session" to "  ")))
        assertNull(LegadoCacheProgress.parse(snapshot + ("running" to 0)))
        assertNull(LegadoCacheProgress.parse(snapshot + ("paused" to -1)))
    }

    @Test
    fun aNewChapterDoesNotInvalidateVisibleButtonsButPauseAndResumeDo() {
        assertTrue(controls.update(active))
        val first = controls.buttonId
        assertFalse(controls.update(active.copy(completed = 30)))
        assertTrue(controls.accepts("pause", first))
        assertTrue(controls.accepts("cancel", first))
        assertFalse(controls.accepts("resume", first))
        assertFalse(controls.accepts("timeout", first))

        assertTrue(controls.update(active.copy(running = 0, paused = 1)))
        val paused = controls.buttonId
        assertNotEquals(first, paused)
        assertFalse(controls.accepts("pause", first))
        assertTrue(controls.accepts("resume", paused))
        assertFalse(controls.accepts("pause", paused))

        assertTrue(controls.update(active))
        assertFalse(controls.accepts("resume", paused))
        assertFalse(controls.accepts("cancel", first))
        assertTrue(controls.accepts("pause", controls.buttonId))
    }

    @Test
    fun staleIntentsCannotControlNewTasksEvenWhenBookCountMatches() {
        controls.update(active)
        val old = controls.buttonId
        controls.update(active.copy(session = "b"))
        assertFalse(controls.accepts("cancel", old))
        val second = controls.buttonId
        controls.update(active.copy(session = "b", paused = 1))
        assertFalse(controls.accepts("pause", second))
        assertEquals("pause", controls.progress?.toggle)
        val last = controls.buttonId
        controls.clear()
        assertFalse(controls.accepts("cancel", last))
        assertFalse(controls.accepts("pause", null))
        controls.update(active)
        assertFalse(controls.accepts("cancel", old))
    }
}
