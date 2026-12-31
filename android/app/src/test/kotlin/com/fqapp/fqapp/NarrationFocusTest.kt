package com.fqapp.fqapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NarrationFocusTest {
    private val callbacks = mutableListOf<(Int) -> Unit>()
    private val events = mutableListOf<Pair<String, String>>()
    private var allowed = true
    private val focus = NarrationFocus(
        request = { callbacks.add(it); allowed },
        abandon = {},
        notify = { owner, action -> events.add(owner to action) }
    )

    @Test fun segmentsAndChaptersReuseTheSessionFocus() {
        repeat(5) { assertTrue(focus.acquire("a")) }
        assertEquals(1, callbacks.size)
        focus.release("stale")
        assertTrue(focus.canPlay("a"))
    }

    @Test fun transientAndDuckPauseOnceAndGainResumesOnce() {
        for (loss in listOf(-2, -3)) {
            focus.acquire("a")
            callbacks.last()(loss)
            callbacks.last()(loss)
            assertFalse(focus.canPlay("a"))
            assertEquals("interruptionPause", events.last().second)
            callbacks.last()(1)
            callbacks.last()(1)
            assertTrue(focus.canPlay("a"))
        }
        assertEquals(listOf("interruptionPause", "interruptionResume", "interruptionPause", "interruptionResume"), events.map { it.second })
    }

    @Test fun manualPauseRetiresPendingGain() {
        focus.acquire("a")
        callbacks.last()(-2)
        focus.release("a")
        callbacks.last()(1)
        assertFalse(focus.canPlay("a"))
        assertEquals(1, events.size)
    }

    @Test fun permanentLossAndNoisyNeverResume() {
        focus.acquire("a")
        callbacks.last()(-1)
        callbacks.last()(1)
        assertEquals(listOf("a" to "interruptionStop"), events)
        focus.acquire("a")
        focus.noisy()
        callbacks.last()(1)
        assertFalse(focus.canPlay("a"))
        assertEquals(2, events.size)
    }

    @Test fun replacedOwnerAndDestroyedSessionIgnoreLateEvents() {
        focus.acquire("a")
        focus.acquire("b")
        callbacks.first()(-1)
        assertTrue(focus.canPlay("b"))
        focus.clear()
        callbacks.last()(-2)
        assertTrue(events.isEmpty())
    }

    @Test fun deniedRequestCannotStartADecoder() {
        allowed = false
        assertFalse(focus.acquire("a"))
        callbacks.last()(1)
        assertFalse(focus.canPlay("a"))
        assertTrue(events.isEmpty())
    }

    @Test fun secondLossRevokesAnEarlierGainWithoutAnotherFocusRequest() {
        focus.acquire("a")
        callbacks.last()(-2)
        callbacks.last()(1)
        callbacks.last()(-2)
        assertFalse(focus.canPlay("a"))
        assertEquals(1, callbacks.size)
    }

    @Test fun requestExceptionClearsOwnership() {
        var abandoned = 0
        val failing = NarrationFocus(
            request = { throw SecurityException("denied") },
            abandon = { abandoned++ },
            notify = { _, _ -> }
        )
        try {
            failing.acquire("a")
            org.junit.Assert.fail("request must fail")
        } catch (_: SecurityException) {
            assertFalse(failing.canPlay("a"))
            assertEquals(null, failing.owner)
            assertEquals(2, abandoned)
        }
    }

}
