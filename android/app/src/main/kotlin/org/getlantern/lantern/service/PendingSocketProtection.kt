package org.getlantern.lantern.service

import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.FileDescriptor
import java.io.IOException

/** Sockets bound to the physical network before Android granted VPN consent. */
internal class PendingSocketProtection {
    private data class SocketIdentity(val device: Long, val inode: Long)

    // At most one entry per process fd slot. No duplicate keeps a closed connection alive.
    private val pending = mutableMapOf<Int, SocketIdentity>()

    fun protectOrBind(fd: Int, protect: (Int) -> Boolean, bind: (FileDescriptor) -> Unit) {
        if (protect(fd)) return
        synchronized(pending) {
            // Consent and a drain may have happened while this dial waited.
            if (protect(fd)) return
            ParcelFileDescriptor.fromFd(fd).use { socket ->
                bind(socket.fileDescriptor)
                pending[fd] = identity(socket.fileDescriptor)
            }
        }
    }

    // Keep fallback registration outside the interval between the last protection
    // and VPN establishment. Dials that already have protection bypass this lock.
    fun <T> withProtectedSockets(protect: (Int) -> Boolean, establish: () -> T): T =
        synchronized(pending) {
            val entries = pending.iterator()
            while (entries.hasNext()) {
                val (fd, expected) = entries.next()
                // The owner may close or reuse fd at any time. Check and protect
                // the same temporary duplicate so reuse cannot redirect protect().
                duplicateIfOpen(fd)?.use { socket ->
                    if (identity(socket.fileDescriptor) == expected && !protect(socket.fd)) {
                        throw IOException("Android declined to protect an existing peer socket")
                    }
                }
                entries.remove()
            }
            establish()
        }

    private fun identity(fd: FileDescriptor): SocketIdentity {
        val stat = Os.fstat(fd)
        return SocketIdentity(stat.st_dev, stat.st_ino)
    }

    private fun duplicateIfOpen(fd: Int): ParcelFileDescriptor? =
        try {
            ParcelFileDescriptor.fromFd(fd)
        } catch (e: IOException) {
            if ((e.cause as? ErrnoException)?.errno != OsConstants.EBADF) throw e
            null
        }
}
