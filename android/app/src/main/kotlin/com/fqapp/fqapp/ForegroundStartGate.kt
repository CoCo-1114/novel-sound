package com.fqapp.fqapp

/** A startService return is not a foreground-ready acknowledgment. Main-thread only. */
internal class ForegroundStartGate(
    private val schedule: (Runnable, Long) -> Unit,
    private val cancelTimer: (Runnable) -> Unit,
    private val now: () -> Long = { System.nanoTime() / 1_000_000L }
) {
    private data class Pending(val owner: String, val deadline: Long, val expiry: Runnable, val reply: (String?) -> Unit)
    private val pending = mutableMapOf<Long, Pending>()
    private var serial = 0L
    var owner: String? = null
        private set

    fun begin(owner: String, reply: (String?) -> Unit): Long {
        if (this.owner != owner) clear()
        this.owner = owner
        val id = ++serial
        val expiry = Runnable { finish(id, "FOREGROUND_SERVICE_TIMEOUT") }
        pending[id] = Pending(owner, now() + 10_000L, expiry, reply)
        schedule(expiry, 10_000L)
        return id
    }

    fun accepts(id: Long, owner: String): Boolean {
        val request = pending[id] ?: return false
        if (now() >= request.deadline) {
            finish(id, "FOREGROUND_SERVICE_TIMEOUT")
            return false
        }
        return request.owner == owner && this.owner == owner
    }

    fun finish(id: Long, error: String? = null) {
        val request = pending.remove(id) ?: return
        cancelTimer(request.expiry)
        request.reply(error ?: if (now() >= request.deadline) "FOREGROUND_SERVICE_TIMEOUT" else null)
    }

    fun clear(owner: String? = null): Boolean {
        if (owner != null && this.owner != null && owner != this.owner) return false
        this.owner = null
        val obsolete = pending.values.toList()
        pending.clear()
        obsolete.forEach { cancelTimer(it.expiry); it.reply("FOREGROUND_SERVICE_CANCELLED") }
        return true
    }
}
