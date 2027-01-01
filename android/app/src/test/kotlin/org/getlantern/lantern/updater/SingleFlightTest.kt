package org.getlantern.lantern.updater

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

class SingleFlightTest {
    private val flights = SingleFlight<Int>(CoroutineScope(Dispatchers.Default + SupervisorJob()))

    @Test
    fun secondCallForTheSameKeyJoinsTheFirst() = runBlocking {
        val runs = AtomicInteger()
        val gate = CompletableDeferred<Unit>()

        val first = flights.join("a") { runs.incrementAndGet(); gate.await(); 1 }
        val second = flights.join("a") { runs.incrementAndGet(); 2 }
        gate.complete(Unit)

        assertSame(first, second)
        assertEquals(1, second.await())
        assertEquals(1, runs.get())
    }

    @Test
    fun finishedJobRunsAgain() = runBlocking {
        assertEquals(1, flights.join("a") { 1 }.await())
        assertEquals(2, flights.join("a") { 2 }.await())
    }

    @Test
    fun failedJobDoesNotBlockTheNext() {
        val failed = flights.join("a") { error("boom") }
        assertThrows(IllegalStateException::class.java) { runBlocking { failed.await() } }

        assertEquals(2, runBlocking { flights.join("a") { 2 }.await() })
    }

    @Test
    fun differentKeyWaitsForTheRunningJob() = runBlocking {
        val order = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()

        val first = flights.join("a") { gate.await(); synchronized(order) { order.add("a") }; 1 }
        val second = flights.join("b") { synchronized(order) { order.add("b") }; 2 }
        gate.complete(Unit)

        assertEquals(2, second.await())
        assertEquals(1, first.await())
        assertEquals(listOf("a", "b"), order)
    }

    @Test
    fun callForTheRunningKeyJoinsItBehindAQueuedOne() = runBlocking {
        val runs = AtomicInteger()
        val gate = CompletableDeferred<Unit>()

        val first = flights.join("a") { runs.incrementAndGet(); gate.await(); 1 }
        val queued = flights.join("b") { 2 }
        val again = flights.join("a") { runs.incrementAndGet(); 3 }
        gate.complete(Unit)

        assertSame(first, again)
        assertEquals(1, again.await())
        assertEquals(2, queued.await())
        assertEquals(1, runs.get())
    }
}
