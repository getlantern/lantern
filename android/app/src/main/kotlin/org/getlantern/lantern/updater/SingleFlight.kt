package org.getlantern.lantern.updater

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async

/** Runs one job at a time; a call for the key already running joins it. */
class SingleFlight<T>(private val scope: CoroutineScope) {
    private var key: String? = null
    private var running: Deferred<T>? = null

    @Synchronized
    fun join(key: String, block: suspend () -> T): Deferred<T> {
        val current = running
        if (current != null && current.isActive && this.key == key) return current
        val next = scope.async {
            // Jobs share the same files, so a different key waits its turn.
            current?.join()
            block()
        }
        this.key = key
        running = next
        return next
    }
}
