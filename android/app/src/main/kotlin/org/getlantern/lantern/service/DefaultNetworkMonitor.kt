package org.getlantern.lantern.service

import android.net.Network
import android.os.Build
import android.system.Os

import lantern.io.libbox.InterfaceUpdateListener
import org.getlantern.lantern.LanternApp
import org.getlantern.lantern.utils.AppLogger
import java.net.NetworkInterface
import java.util.concurrent.Executors

object DefaultNetworkMonitor {
    private const val TAG = "DefaultNetworkMonitor"
    private const val NO_INTERFACE_NAME = ""
    private const val NO_INTERFACE_INDEX = -1
    private const val INTERFACE_RESOLUTION_RETRY_COUNT = 10
    private const val INTERFACE_RESOLUTION_RETRY_DELAY_MS = 100L

    private data class ResolvedInterface(
        val name: String,
        val index: Int,
    )

    private class BoxMonitor(val listener: InterfaceUpdateListener) {
        @Volatile
        var latestNetwork: Network? = null

        // Accessed only on the update executor. A refresh can reuse an interface
        // only when this particular listener has already received it.
        var reportedNetwork: Network? = null
    }

    private val boxSubscription = Any()
    @Volatile
    private var boxMonitor: BoxMonitor? = null
    // Preserve the VPN's immediate, unfiltered startup seed until the network
    // callback supplies an underlying network (or reports a loss).
    @Volatile
    private var vpnSeed: Network? = null
    val defaultNetwork: Network? get() = DefaultNetworkListener.currentNetwork ?: vpnSeed

    suspend fun start(onNetworkChange: (Network?) -> Unit) {
        vpnSeed = LanternApp.connectivity.activeNetwork
        onNetworkChange(defaultNetwork)
        DefaultNetworkListener.start(this) { network ->
            vpnSeed = null
            onNetworkChange(network)
        }
    }

    suspend fun stop() {
        DefaultNetworkListener.stop(this)
        vpnSeed = null
    }

    suspend fun require(): Network = defaultNetwork ?: DefaultNetworkListener.get()

    // Radiance shares one platform listener across the tunnel and peer boxes.
    // Its subscription must outlive the VPN whenever a peer is still sharing.
    suspend fun startInterfaceMonitor(listener: InterfaceUpdateListener) {
        boxMonitor = BoxMonitor(listener)
        try {
            vpnSeed?.let(::checkDefaultInterfaceUpdate)
            DefaultNetworkListener.start(boxSubscription, ::checkDefaultInterfaceUpdate)
        } catch (e: Exception) {
            boxMonitor = null
            throw e
        }
    }

    suspend fun stopInterfaceMonitor() {
        boxMonitor = null
        DefaultNetworkListener.stop(boxSubscription)
    }

    // Default-network callbacks arrive on the main looper, so resolution runs on a
    // single background thread to keep the retry loop's sleeps and the JNI call off
    // the UI thread while still applying updates in network-change order. The monitor
    // is a process-wide singleton; the daemon worker intentionally lives for the
    // process lifetime, so there is no per-session shutdown.
    private val updateExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "default-interface-monitor").apply { isDaemon = true }
    }

    private fun isCurrent(monitor: BoxMonitor, network: Network?) =
        boxMonitor === monitor && monitor.latestNetwork == network

    private fun checkDefaultInterfaceUpdate(newNetwork: Network?) {
        val monitor = boxMonitor ?: return
        monitor.latestNetwork = newNetwork
        android.util.Log.i("PeerMonitorQA", "Android callback queued network=$newNetwork")
        updateExecutor.execute {
            if (!isCurrent(monitor, newNetwork)) return@execute
            val resolved = newNetwork?.let(::resolveDefaultInterface)
            // Resolution can take a second. A newer handover or a closed
            // subscription makes both a successful lookup and a loss obsolete.
            if (!isCurrent(monitor, newNetwork)) return@execute

            if (resolved != null) {
                monitor.reportedNetwork = newNetwork
                AppLogger.i(TAG, "Default interface resolved: ${resolved.name} (index ${resolved.index})")
                monitor.listener.updateDefaultInterface(resolved.name, resolved.index, false, false)
                android.util.Log.i("PeerMonitorQA", "libbox consumed network=$newNetwork name=${resolved.name} index=${resolved.index}")
                return@execute
            }

            if (newNetwork != null) {
                AppLogger.w(TAG, "Failed to resolve interface for the current default network")
                if (newNetwork == monitor.reportedNetwork) return@execute
            }

            // Android may deliver the replacement before it reports loss of
            // the old network. Don't keep using the old interface in that case.
            monitor.reportedNetwork = null
            AppLogger.i(TAG, "Clearing default interface")
            monitor.listener.updateDefaultInterface(NO_INTERFACE_NAME, NO_INTERFACE_INDEX, false, false)
            android.util.Log.i("PeerMonitorQA", "libbox consumed loss network=$newNetwork")
        }
    }

    private fun resolveDefaultInterface(network: Network): ResolvedInterface? {
        repeat(INTERFACE_RESOLUTION_RETRY_COUNT) { attempt ->
            // getLinkProperties can briefly return null (or a null interfaceName)
            // right after a network change, so resolve inside the retry loop.
            val interfaceName = LanternApp.connectivity
                .getLinkProperties(network)
                ?.interfaceName

            if (interfaceName != null) {
                // getByName relies on the interface-enumeration syscall, which is
                // restricted on some Android versions/ROMs (returns null or throws
                // there); Os.if_nametoindex recovers the index so the default
                // interface is still delivered, otherwise every outbound fails to bind.
                val interfaceIndex = getInterfaceIndex(interfaceName)
                if (interfaceIndex > 0) {
                    return ResolvedInterface(interfaceName, interfaceIndex)
                }
            }

            val hasMoreAttempts = attempt < INTERFACE_RESOLUTION_RETRY_COUNT - 1
            if (hasMoreAttempts && !sleepBeforeRetry()) {
                return null
            }
        }

        return null
    }

    private fun getInterfaceIndex(interfaceName: String): Int {
        val indexByName = try {
            NetworkInterface.getByName(interfaceName)?.index
        } catch (e: Exception) {
            AppLogger.w(
                TAG,
                "getByName failed for $interfaceName; falling back to if_nametoindex",
                e
            )
            null
        }
        if (indexByName != null) {
            return indexByName
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Os.if_nametoindex(interfaceName)
        } else {
            0
        }
    }

    private fun sleepBeforeRetry(): Boolean =
        try {
            Thread.sleep(INTERFACE_RESOLUTION_RETRY_DELAY_MS)
            true
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
}
