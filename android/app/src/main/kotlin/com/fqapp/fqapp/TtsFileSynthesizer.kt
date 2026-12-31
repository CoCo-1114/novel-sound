package com.fqapp.fqapp

import android.content.Context
import android.os.Handler
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.io.File
import java.util.Locale

/**
 * Silent synthesis owns a separate TTS instance. It never requests audio focus
 * and cannot stop Media3 or the direct-speech/preview engine.
 * All transitions run on the platform thread; callbacks are identity checked.
 */
internal class TtsFileSynthesizer(
    private val directory: File,
    private val factory: (String?, (Boolean) -> Unit) -> Engine,
    private val dispatch: (() -> Unit) -> Unit,
    private val deadline: (() -> Unit) -> (() -> Unit),
    private val maxInputLength: Int = 4000,
) {
    interface Engine {
        fun synthesize(spec: Spec, file: File, complete: (Boolean) -> Unit): Boolean
        fun close()
    }
    data class Spec(
        val id: String, val text: String, val engine: String?,
        val voice: String?, val rate: Float, val pitch: Float,
    )
    private class Job(val spec: Spec, val file: File, val result: (File?, String?) -> Unit) {
        var failed = false
        var cancelDeadline: (() -> Unit)? = null
    }
    private var active: Job? = null
    private var engine: Engine? = null
    private var engineName: String? = null
    private var ready = false

    fun synthesize(spec: Spec, result: (File?, String?) -> Unit) {
        if (active != null) {
            result(null, "系统语音合成忙碌"); return
        }
        if (spec.id.isBlank() || spec.text.isBlank() || spec.text.length > maxInputLength ||
            !spec.rate.isFinite() || !spec.pitch.isFinite() ||
            spec.rate !in 0.5f..3f || spec.pitch !in 0.5f..2f) {
            result(null, "无效的系统语音参数"); return
        }
        directory.mkdirs()
        val job = Job(spec, File.createTempFile("speech-", ".wav", directory), result)
        active = job
        job.cancelDeadline = deadline {
            if (active === job) finish(job, "系统语音合成超时")
        }
        try {
            if (ready && engineName == spec.engine) {
                start(job)
            } else {
                engine?.close()
                engine = null
                ready = false
                engineName = spec.engine
                engine = factory(spec.engine) { ok ->
                    dispatch {
                        if (active === job) {
                            if (ok) { ready = true; start(job) }
                            else finish(job, "系统语音引擎初始化失败")
                        }
                    }
                }
            }
        } catch (_: Exception) {
            finish(job, "系统语音引擎不可用")
        }
    }

    private fun start(job: Job) {
        if (active !== job) return
        try {
            val accepted = engine?.synthesize(job.spec, job.file) { ok ->
                dispatch {
                    if (active !== job) {
                        // A cancelled engine may complete after shutdown.
                        if (job.failed) job.file.delete()
                    } else if (!ok || job.file.length() <= 44) {
                        finish(job, "系统语音合成失败或输出为空")
                    } else {
                        finish(job, null)
                    }
                }
            } == true
            if (!accepted) finish(job, "系统引擎不支持文件合成")
        } catch (_: Exception) {
            finish(job, "系统语音合成失败")
        }
    }

    private fun finish(job: Job, error: String?) {
        if (active !== job) return
        active = null
        job.cancelDeadline?.invoke()
        if (error != null) {
            job.failed = true
            ready = false
            try { engine?.close() } catch (_: Exception) {}
            engine = null
            job.file.delete()
        }
        job.result(if (error == null) job.file else null, error)
    }

    fun cancel(id: String) {
        active?.takeIf { it.spec.id == id }?.let { finish(it, "系统语音合成已取消") }
    }

    fun close() {
        active?.let { finish(it, "系统语音合成已关闭") }
        try { engine?.close() } catch (_: Exception) {}
        engine = null
        ready = false
    }

    companion object {
        fun android(context: Context, handler: Handler): TtsFileSynthesizer =
            TtsFileSynthesizer(
                File(context.cacheDir, "system-tts-staging").apply {
                    // Only on worker creation: discard files orphaned by process death.
                    mkdirs()
                    listFiles()?.forEach { it.delete() }
                },
                { name, initialized -> AndroidEngine(context, name, initialized) },
                { task -> handler.post { task() }; Unit },
                { task ->
                    val runnable = Runnable { task() }
                    handler.postDelayed(runnable, 30_000)
                    val cancel: () -> Unit = { handler.removeCallbacks(runnable) }
                    cancel
                },
                maxInputLength = TextToSpeech.getMaxSpeechInputLength(),
            )
    }

    private class AndroidEngine(
        context: Context, name: String?, initialized: (Boolean) -> Unit,
    ) : Engine {
        private val tts = TextToSpeech(context, { initialized(it == TextToSpeech.SUCCESS) }, name)
        override fun synthesize(spec: Spec, file: File, complete: (Boolean) -> Unit): Boolean {
            // Explicit engines must not silently fall back to a different one.
            if (spec.engine != null && tts.engines.none { it.name == spec.engine }) return false
            if (!selectSystemTtsVoice(
                spec.voice,
                chinese = { tts.setLanguage(Locale.SIMPLIFIED_CHINESE) >= TextToSpeech.LANG_AVAILABLE },
                named = { name ->
                    val voice = tts.voices?.firstOrNull { it.name == name }
                    voice != null && tts.setVoice(voice) == TextToSpeech.SUCCESS
                },
            )) return false
            if (tts.setSpeechRate(spec.rate) != TextToSpeech.SUCCESS ||
                tts.setPitch(spec.pitch) != TextToSpeech.SUCCESS) return false
            tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(id: String?) {}
                override fun onDone(id: String?) { if (id == spec.id) complete(true) }
                @Deprecated("Legacy Android callback")
                override fun onError(id: String?) { if (id == spec.id) complete(false) }
                override fun onError(id: String?, errorCode: Int) { if (id == spec.id) complete(false) }
                override fun onStop(id: String?, interrupted: Boolean) { if (id == spec.id) complete(false) }
            })
            return tts.synthesizeToFile(spec.text, null, file, spec.id) == TextToSpeech.SUCCESS
        }
        override fun close() { try { tts.stop() } finally { tts.shutdown() } }
    }
}
