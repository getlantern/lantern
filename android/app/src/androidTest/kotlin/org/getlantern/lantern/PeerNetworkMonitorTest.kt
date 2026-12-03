package org.getlantern.lantern

import android.content.Intent
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.ParcelFileDescriptor
import android.system.Os
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.ServiceTestRule
import androidx.test.runner.AndroidJUnit4
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import lantern.io.libbox.InterfaceUpdateListener
import org.getlantern.lantern.service.DefaultNetworkMonitor
import org.getlantern.lantern.service.LanternVpnService
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PeerNetworkMonitorTest {
    @JvmField
    @Rule
    val service = ServiceTestRule()

    @Test
    fun peerKeepsPhysicalNetworkAcrossVpnMonitorStop() {
        // Run in its own instrumentation session so Flutter's VPN consent grant
        // and tunnel listener cannot replace the standalone peer's listener.
        assumeTrue(InstrumentationRegistry.getArguments().getString("class") == javaClass.name)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        assertNotNull("Test needs a fresh install without VPN consent", VpnService.prepare(context))
        val intent = Intent(context, LanternVpnService::class.java).setAction(VpnService.SERVICE_INTERFACE)
        service.startService(intent)
        val platform = LanternVpnService.instance
        val ready = CountDownLatch(1)
        val listener = object : InterfaceUpdateListener {
            override fun updateDefaultInterface(name: String, index: Int, isExpensive: Boolean, isConstrained: Boolean) {
                if (name.isNotEmpty() && index > 0) ready.countDown()
            }

            override fun updateNetworkPath(networkPath: String) = Unit
        }
        platform.startDefaultInterfaceMonitor(listener)
        try {
            assertTrue("Standalone peer did not receive a network", ready.await(15, TimeUnit.SECONDS))
            assertPhysicalSocket(platform)

            // Exercise the same ownership transitions as VPN connect/disconnect.
            runBlocking {
                DefaultNetworkMonitor.start {}
                DefaultNetworkMonitor.stop()
            }
            assertPhysicalSocket(platform)
        } finally {
            platform.closeDefaultInterfaceMonitor(listener)
        }
        assertNull("Last peer listener kept the network subscription", DefaultNetworkMonitor.defaultNetwork)
    }

    private fun assertPhysicalSocket(platform: LanternVpnService) {
        val network = checkNotNull(DefaultNetworkMonitor.defaultNetwork) { "Peer lost its network" }
        val connectivity = LanternApp.connectivity
        val capabilities = checkNotNull(connectivity.getNetworkCapabilities(network))
        assertTrue(capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN))
        val link = checkNotNull(connectivity.getLinkProperties(network))
        val route = link.routes.first { it.isDefaultRoute }
        val destination = if (route.destination.address.address.size == 4) "192.0.2.1" else "2001:db8::1"
        DatagramSocket().use { socket ->
            ParcelFileDescriptor.fromDatagramSocket(socket).use { callerFd ->
                platform.autoDetectInterfaceControl(callerFd.fd)
                Os.fstat(callerFd.fileDescriptor)
                // UDP connect selects a source address without sending any packets.
                socket.connect(InetAddress.getByName(destination), 443)
                assertTrue(
                    "Peer socket used a different interface",
                    link.linkAddresses.any { it.address == socket.localAddress },
                )
            }
        }
    }
}
