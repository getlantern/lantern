package org.getlantern.lantern.service

import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.FileDescriptor
import java.io.IOException
import org.getlantern.lantern.utils.AppLogger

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
            pending.entries.removeAll { (fd, expected) -> protectIfStillOpen(fd, expected, protect) }
            establish()
        }

    private fun identity(fd: FileDescriptor): SocketIdentity {
        val stat = Os.fstat(fd)
        return SocketIdentity(stat.st_dev, stat.st_ino)
    }

    // Drop closed, reused and protected sockets. Keep only the identity of a
    // failed socket so a later VPN start can retry it if it is still open.
    private fun protectIfStillOpen(fd: Int, expected: SocketIdentity, protect: (Int) -> Boolean): Boolean {
        val failure = try {
            // Check and protect the same duplicate so fd reuse cannot redirect protect().
            ParcelFileDescriptor.fromFd(fd).use { socket ->
                if (identity(socket.fileDescriptor) != expected || protect(socket.fd)) return true
            }
            null
        } catch (e: IOException) {
            if ((e.cause as? ErrnoException)?.errno == OsConstants.EBADF) return true
            e
        } catch (e: ErrnoException) {
            e
        }
        AppLogger.w("PendingSocketProtection", "Could not protect an existing peer socket. Continuing VPN startup.", failure)
        return false
    }
}
