package com.fqapp.fqapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LegadoWebViewMatchTest {
    @Test
    fun cookiesRequireTheSameSchemeHostAndEffectivePort() {
        val start = "https://books.example.test/index"
        assertTrue(sharesWebViewOrigin(start, "https://BOOKS.example.test:443/final"))
        assertFalse(sharesWebViewOrigin(start, "https://books.example.test:444/final"))
        assertFalse(sharesWebViewOrigin(start, "http://books.example.test/final"))
        assertFalse(sharesWebViewOrigin(start, "https://other.example.test/final"))
        assertFalse(sharesWebViewOrigin("", ""))
    }

    @Test
    fun resourceMustMatchEntireUrlAndNeverANavigation() {
        val url = "https://cdn.example.test/book.json"
        val match = LegadoWebViewMatch(Regex(Regex.escape(url)), false, "https://books.example.test/")
        assertFalse(match.accept("$url.backup", navigation = false))
        assertFalse(match.accept(url, navigation = true))
        assertEquals("", match.url)
        assertTrue(match.accept(url, navigation = false))
        assertEquals(url, match.url)
    }

    @Test
    fun navigationIgnoresInitialPageAndFirstSubresource() {
        val start = "https://books.example.test/"
        val match = LegadoWebViewMatch(Regex(".*"), true, start)
        assertFalse(match.accept(start, navigation = true))
        assertFalse(match.accept("file:///ignored", navigation = true))
        assertFalse(match.accept(start + "logo.png", navigation = false))
        assertTrue(match.accept(start + "chapter", navigation = true))
        assertFalse(match.accept(start + "other", navigation = true))
        assertEquals(start + "chapter", match.url)
    }

    @Test
    fun lateMatchesStayPendingUntilTheFirstHitOrTheRequestDeadline() {
        val start = "https://books.example.test/"
        val target = start + "chapter"
        var clock = 11_000L
        val request = LegadoWebViewTiming(2_000L) { clock }
        val resource = LegadoWebViewMatch(Regex(Regex.escape(target)), false, start)
        val navigation = LegadoWebViewMatch(Regex(Regex.escape(target)), true, start)
        assertFalse(LegadoWebViewMatch(null, false, start).waitingForMatch)
        assertFalse(resource.accept(start + "logo", navigation = false))
        clock += 1_500L
        assertTrue(request.active)
        assertTrue(resource.waitingForMatch)
        assertTrue(navigation.waitingForMatch)
        assertTrue(resource.accept(target, navigation = false))
        assertTrue(navigation.accept(target, navigation = true))
        assertFalse(resource.waitingForMatch)
        assertFalse(navigation.waitingForMatch)
        clock += 500L
        assertFalse(request.active)
        val interactive = LegadoWebViewTiming(null) { clock }
        clock += 120_000L
        assertTrue(interactive.active)
    }

    @Test
    fun onlyAbsentJsResultsNeedBoundedPolling() {
        assertEquals(1_000L, LegadoWebViewTiming.initialDelay(0, hasJs = false))
        assertEquals(100L, LegadoWebViewTiming.initialDelay(0, hasJs = true))
        assertEquals(600L, LegadoWebViewTiming.initialDelay(500L, hasJs = true))
        for (absent in listOf(null, "", "null", "undefined")) {
            assertTrue(LegadoWebViewTiming.needsResult(absent))
        }
        for (value in listOf("\"\"", "\"null\"", "false", "0", "[]", "{}")) {
            assertFalse(LegadoWebViewTiming.needsResult(value))
        }
        assertEquals(
            listOf(200L, 400L, 600L, 800L, 1_000L, 1_000L),
            (0..5).map { LegadoWebViewTiming.retryDelay(it) },
        )
        assertEquals(1_000L, LegadoWebViewTiming.retryDelay(30))
        assertNull(LegadoWebViewTiming.retryDelay(31))
    }
}
