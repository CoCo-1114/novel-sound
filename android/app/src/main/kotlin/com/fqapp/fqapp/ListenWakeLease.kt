package com.fqapp.fqapp

/** Service-owned protection, including intervals with no decoder. Not a restart policy. */
internal class ListenWakeLease(
    private val acquire: (Long) -> Unit,
    private val release: () -> Unit,
    private val schedule: (Runnable, Long) -> Unit,
    private val cancel: (Runnable) -> Unit
) {
    private var expiry: Runnable? = null

    fun update(playWhenReady: Boolean) {
        clear()
        if (!playWhenReady) return
        try {
            acquire(TIMEOUT_MS)
            val task = object : Runnable {
                override fun run() {
                    if (expiry !== this) return
                    clear()
                }
            }
            expiry = task
            schedule(task, TIMEOUT_MS)
        } catch (error: Exception) {
            clear()
            throw error
        }
    }

    fun clear() {
        expiry?.let(cancel)
        expiry = null
        release()
    }

    companion object {
        // Match listen-time's read-aloud lease; updates renew it, abandoned work expires.
        const val TIMEOUT_MS = 30 * 60_000L
    }
}
