package org.getlantern.lantern.updater

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async

/** Runs one job at a time; a call for a key that is queued or running joins it. */
class SingleFlight<T>(private val scope: CoroutineScope) {
    private val active = mutableMapOf<String, Deferred<T>>()
    private var last: Job? = null

    @Synchronized
    fun join(key: String, block: suspend () -> T): Deferred<T> {
        active.values.removeAll { !it.isActive }
        active[key]?.let { return it }
        val previous = last
        val next = scope.async {
            // Jobs share the same files, so each waits for the one before it.
            previous?.join()
            block()
        }
        active[key] = next
        last = next
        return next
    }
}
