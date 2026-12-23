package org.getlantern.lantern.handler

import java.util.concurrent.atomic.AtomicReference

/** Keeps the active VPN in sync when a split tunnel edit fails after changing memory. */
internal class SplitTunnelEdits(private val onChanged: () -> Unit) {
    // Each failure gets a distinct marker so a stale read can't clear a newer failure.
    private val pendingRecovery = AtomicReference<Any?>()

    /** Recheck the live rules even when Radiance reports a save error. */
    fun <T> write(edit: () -> T): T = try {
        edit()
    } catch (e: Exception) {
        pendingRecovery.set(Any())
        throw e
    } finally {
        onChanged()
    }

    /** The Go core retries a failed save on the next read. Only that refresh needs a signal. */
    fun <T> read(load: () -> T): T {
        val pending = pendingRecovery.get() ?: return load()
        return load().also {
            if (pendingRecovery.compareAndSet(pending, null)) onChanged()
        }
    }
}
