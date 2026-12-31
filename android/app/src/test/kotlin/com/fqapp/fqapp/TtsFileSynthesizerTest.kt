package com.fqapp.fqapp

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

class TtsFileSynthesizerTest {
    private val directory = Files.createTempDirectory("tts-files").toFile()
    private val tasks = ArrayDeque<() -> Unit>()
    private val engines = mutableListOf<FakeEngine>()
    private var timeout: (() -> Unit)? = null
    private val replies = mutableListOf<Pair<File?, String?>>()
    private val worker = TtsFileSynthesizer(
        directory,
        { _, initialized -> FakeEngine(initialized).also { engines.add(it) } },
        { tasks.add(it) },
        { task -> timeout = task; { if (timeout === task) timeout = null } },
    )
    private fun drain() { while (tasks.isNotEmpty()) tasks.removeFirst()() }
    private fun spec(id: String = "a", engine: String = "engine.a") =
        TtsFileSynthesizer.Spec(id, "测试", engine, "voice", 1.5f, 1.2f)
    private fun start(id: String = "a", engine: String = "engine.a") {
        worker.synthesize(spec(id, engine)) { file, error -> replies.add(file to error) }
    }
    private fun ready() { engines.last().initialized(true); drain() }
    @After fun cleanup() { worker.close(); directory.deleteRecursively() }

    @Test fun successfulOutputReusesEngineAndDuplicateCallbackCannotDeletePublishedFile() {
        start(); ready()
        val engine = engines.single()
        engine.finish(100); drain()
        assertNull(replies.single().second)
        val file = replies.single().first!!
        assertEquals(100L, file.length())
        engine.finish(100); drain()
        assertTrue(file.exists())
        assertEquals(1, replies.size)
        start("b")
        assertEquals(1, engines.size)
        assertEquals(2, engine.started)
        assertEquals(1.5f, engine.spec!!.rate)
        assertEquals(1.2f, engine.spec!!.pitch)
    }

    @Test fun cancelDuringInitializationSuppressesLateInitAndDoesNotCancelSuccessor() {
        start()
        val old = engines.single()
        worker.cancel("a")
        assertTrue(old.closed)
        start("b")
        worker.cancel("a")
        old.initialized(true); drain()
        assertEquals(0, old.started)
        ready()
        engines.last().finish(100); drain()
        assertEquals(2, replies.size)
        assertNotNull(replies.first().second)
        assertNull(replies.last().second)
    }

    @Test fun cancellationDeletesLateOutputAndIgnoresOldCompletion() {
        start(); ready()
        val old = engines.single()
        worker.cancel("a")
        start("b"); ready()
        old.finish(100); drain()
        assertFalse(old.file!!.exists())
        assertEquals(1, replies.size)
        engines.last().finish(100); drain()
        assertNull(replies.last().second)
        assertTrue(replies.last().first!!.exists())
    }

    @Test fun timeoutShutsDownEngineAndNextRequestCanRetry() {
        start(); ready()
        timeout!!.invoke()
        assertTrue(engines.single().closed)
        assertNotNull(replies.single().second)
        start("b"); ready()
        engines.last().finish(100); drain()
        assertNull(replies.last().second)
    }

    @Test fun switchingEngineClosesOldEngineBeforeNewSynthesis() {
        start(); ready()
        engines.single().finish(100); drain()
        start("b", "engine.b")
        assertTrue(engines.first().closed)
        assertEquals(0, engines.last().started)
        ready()
        assertEquals(1, engines.last().started)
    }

    @Test fun rejectedEmptyAndFailedOutputNeverPublishesFile() {
        start(); ready()
        engines.last().finish(44); drain()
        assertNotNull(replies.last().second)
        assertTrue(directory.listFiles()!!.isEmpty())
        start("b")
        engines.last().accepted = false
        ready()
        assertNotNull(replies.last().second)
        start("c"); ready()
        engines.last().finish(100, false); drain()
        assertNotNull(replies.last().second)
        assertTrue(directory.listFiles()!!.isEmpty())
    }

    @Test fun closeCompletesPendingResultExactlyOnce() {
        start(); ready()
        val engine = engines.single()
        worker.close()
        engine.finish(100); drain()
        worker.close()
        assertEquals(1, replies.size)
        assertNotNull(replies.single().second)
        assertTrue(directory.listFiles()!!.isEmpty())
    }

    @Test fun busyRequestIsRejectedWithoutDisturbingActiveRequest() {
        start(); ready()
        start("b")
        assertEquals(1, engines.size)
        assertNotNull(replies.single().second)
        engines.single().finish(100); drain()
        assertNull(replies.last().second)
    }

    @Test fun sentenceBoundaryPunctuationMayExceedThePrefetchTarget() {
        for ((index, suffix) in listOf("。", "。”」").withIndex()) {
            worker.synthesize(spec("long-$index").copy(text = "甲".repeat(300) + suffix)) { file, error ->
                replies.add(file to error)
            }
            if (index == 0) ready()
            engines.last().finish(100); drain()
            assertNull(replies.last().second)
        }
    }

    @Test fun platformLimitStillRejectsOversizedInputWithoutStartingEngine() {
        worker.synthesize(spec().copy(text = "甲".repeat(4001))) { file, error -> replies.add(file to error) }
        assertNotNull(replies.single().second)
        assertTrue(engines.isEmpty())
    }

    private class FakeEngine(val initialized: (Boolean) -> Unit) : TtsFileSynthesizer.Engine {
        var started = 0
        var closed = false
        var accepted = true
        var file: File? = null
        var spec: TtsFileSynthesizer.Spec? = null
        var complete: ((Boolean) -> Unit)? = null
        override fun synthesize(spec: TtsFileSynthesizer.Spec, file: File, complete: (Boolean) -> Unit): Boolean {
            started++
            this.spec = spec
            this.file = file
            this.complete = complete
            return accepted
        }
        fun finish(size: Int, success: Boolean = true) {
            file!!.writeBytes(ByteArray(size))
            complete!!(success)
        }
        override fun close() { closed = true }
    }
}
