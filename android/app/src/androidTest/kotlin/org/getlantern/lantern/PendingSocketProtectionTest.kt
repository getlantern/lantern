package org.getlantern.lantern

import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import androidx.test.runner.AndroidJUnit4
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.getlantern.lantern.service.PendingSocketProtection
import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PendingSocketProtectionTest {
    private val tracker = PendingSocketProtection()

    private fun withSocketPair(test: (ParcelFileDescriptor, ParcelFileDescriptor) -> Unit) {
        val (first, second) = ParcelFileDescriptor.createSocketPair()
        first.use { second.use { test(first, second) } }
    }

    private fun remember(fd: Int) = tracker.protectOrBind(fd, { false }) {}

    private fun drain(protect: (Int) -> Boolean) = tracker.withProtectedSockets(protect) {}

    @Test
    fun closingTheOriginalSocketSendsEofBeforeAnyDrain() = withSocketPair { owner, peer ->
        remember(owner.fd)
        owner.close()
        val poll = StructPollfd().apply {
            fd = peer.fileDescriptor
            events = OsConstants.POLLIN.toShort()
        }
        assertEquals("Closing the caller's socket must release its connection", 1, Os.poll(arrayOf(poll), 1000))
        assertEquals(0, Os.read(peer.fileDescriptor, ByteArray(1), 0, 1))
        drain { error("Closed socket must be skipped") }
    }

    @Test
    fun ignoresReusedFdAndProtectsTheValidatedDuplicate() = withSocketPair { original, unrelated ->
        val inode = Os.fstat(original.fileDescriptor).st_ino
        // A detached duplicate is a raw fd owned by this test. Reassign that
        // slot with dup2 without modifying a descriptor managed by Java.
        val raw = ParcelFileDescriptor.fromFd(original.fd).detachFd()
        try {
            remember(raw)
            Os.dup2(unrelated.fileDescriptor, raw)
            drain { error("A replacement socket must never be protected") }

            Os.dup2(original.fileDescriptor, raw)
            remember(raw)
            var protected = 0
            drain { duplicate ->
                assertNotEquals(raw, duplicate)
                Os.dup2(unrelated.fileDescriptor, raw)
                ParcelFileDescriptor.fromFd(duplicate).use {
                    assertEquals(inode, Os.fstat(it.fileDescriptor).st_ino)
                }
                protected++
                true
            }
            assertEquals(1, protected)
            ParcelFileDescriptor.fromFd(raw).use {
                assertEquals(Os.fstat(unrelated.fileDescriptor).st_ino, Os.fstat(it.fileDescriptor).st_ino)
            }
        } finally {
            ParcelFileDescriptor.adoptFd(raw).close()
        }
    }

    @Test
    fun failedProtectionAllowsStartupAndRetriesOnlyTheFailedSocket() = withSocketPair { first, second ->
        remember(first.fd)
        remember(second.fd)
        val firstInode = Os.fstat(first.fileDescriptor).st_ino
        val secondInode = Os.fstat(second.fileDescriptor).st_ino
        val attempts = mutableListOf<Long>()
        fun inodeOf(duplicate: Int) = ParcelFileDescriptor.fromFd(duplicate).use {
            Os.fstat(it.fileDescriptor).st_ino
        }

        val started = tracker.withProtectedSockets({ duplicate ->
            val inode = inodeOf(duplicate)
            attempts.add(inode)
            inode != firstInode
        }) {
            assertEquals(listOf(firstInode, secondInode), attempts)
            true
        }
        assertTrue(started)

        // Both caller-owned sockets still carry traffic after the failed protection.
        val received = ByteArray(1)
        assertEquals(1, Os.write(first.fileDescriptor, byteArrayOf(42), 0, 1))
        assertEquals(1, Os.read(second.fileDescriptor, received, 0, 1))
        assertEquals(42.toByte(), received[0])

        attempts.clear()
        drain { duplicate -> attempts.add(inodeOf(duplicate)) }
        assertEquals(listOf(firstInode), attempts)
        drain { error("Secured sockets must be removed") }
    }

    @Test
    fun rechecksConsentIfDrainRacesAFailedInitialProtect() = withSocketPair { owner, _ ->
        val firstProtect = CountDownLatch(1)
        val resumeDial = CountDownLatch(1)
        val retrying = CountDownLatch(1)
        val dialComplete = CountDownLatch(1)
        val canProtect = AtomicBoolean(false)
        val worker = Executors.newSingleThreadExecutor()
        try {
            val dial = worker.submit {
                var attempts = 0
                try {
                    tracker.protectOrBind(owner.fd, {
                        if (++attempts == 1) {
                            firstProtect.countDown()
                            assertTrue(resumeDial.await(5, TimeUnit.SECONDS))
                            retrying.countDown()
                            false
                        } else {
                            canProtect.get()
                        }
                    }) { error("This dial should be protected once establishment completes") }
                } finally {
                    dialComplete.countDown()
                }
            }
            assertTrue(firstProtect.await(5, TimeUnit.SECONDS))
            tracker.withProtectedSockets({ error("No registered fallback yet") }) {
                resumeDial.countDown()
                assertTrue(retrying.await(5, TimeUnit.SECONDS))
                assertFalse("Fallback entered during VPN establishment", dialComplete.await(150, TimeUnit.MILLISECONDS))
                canProtect.set(true)
            }
            dial.get(5, TimeUnit.SECONDS)
            drain { error("A post-consent socket must not remain pending") }
        } finally {
            resumeDial.countDown()
            worker.shutdownNow()
        }
    }
}
