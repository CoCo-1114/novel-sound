package com.fqapp.fqapp

/** One focus lease per narration session, independent of its clip decoders. */
internal class NarrationFocus(
    private val request: ((Int) -> Unit) -> Boolean,
    private val abandon: () -> Unit,
    private val notify: (String, String) -> Unit
) {
    var owner: String? = null
        private set
    private var epoch = 0
    private var granted = false
    private var interrupted = false

    fun canPlay(id: String) = owner == id && granted

    fun acquire(id: String): Boolean {
        if (canPlay(id)) return true
        clear()
        owner = id
        val current = epoch
        val accepted = try {
            request { change ->
                if (epoch == current && owner == id) {
                    when (change) {
                        1 -> if (interrupted) {
                            interrupted = false
                            granted = true
                            notify(id, "interruptionResume")
                        }
                        -1 -> {
                            clear()
                            notify(id, "interruptionStop")
                        }
                        -2, -3 -> {
                            granted = false
                            if (!interrupted) {
                                interrupted = true
                                notify(id, "interruptionPause")
                            }
                        }
                    }
                }
            }
        } catch (error: RuntimeException) {
            clear()
            throw error
        }
        if (epoch != current || owner != id) return false
        granted = accepted && !interrupted
        if (!accepted) clear()
        return granted
    }

    fun release(id: String) {
        if (owner == id) clear()
    }

    fun noisy() {
        val id = owner ?: return
        clear()
        notify(id, "interruptionStop")
    }

    fun clear() {
        ++epoch
        owner = null
        granted = false
        interrupted = false
        abandon()
    }
}
