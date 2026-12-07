package org.getlantern.lantern

import android.content.Intent
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.util.Log
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.ServiceTestRule
import androidx.test.runner.AndroidJUnit4
import java.util.UUID
import kotlinx.coroutines.runBlocking
import lantern.io.peerfixture.Peerfixture
import org.getlantern.lantern.service.DefaultNetworkMonitor
import org.getlantern.lantern.service.LanternVpnService
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class LivePeerTrafficTest {
    @JvmField
    @Rule
    val service = ServiceTestRule()

    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val args = InstrumentationRegistry.getArguments()
    private val evidenceFailures = mutableListOf<String>()
    private var directStream: java.net.Socket? = null
    private var protectedStream: java.net.Socket? = null
    private var afterConsentBound: java.net.Socket? = null

    @Test
    fun verifiedPeerTransfersAcrossVpnAndNetworkChanges() {
        assumeTrue(args.getString("class") == javaClass.name)
        val context = instrumentation.targetContext
        assertNotNull("Start this scenario on a fresh install without VPN consent", VpnService.prepare(context))
        service.startService(Intent(context, LanternVpnService::class.java).setAction(VpnService.SERVICE_INTERFACE))
        val platform = LanternVpnService.instance
        try {
            Peerfixture.start(platform)
            waitFor("peer to acquire its physical network") {
                val network = DefaultNetworkMonitor.defaultNetwork
                network != null && LanternApp.connectivity.getNetworkCapabilities(network)
                    ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == true
            }
            exchange("before-consent")
            checkStream("before-consent", start = true)
            grantVpnConsent()
            assertNull("Android did not prepare the VPN provider", VpnService.prepare(context))

            if (hostEcho() != null) {
                observe("post-consent protected control before VPN") {
                    val socket = java.net.Socket()
                    protectedStream = socket
                    socket.bind(java.net.InetSocketAddress(0))
                    check(platform.protect(socket)) { "post-consent protect() denied" }
                    socket.soTimeout = 3000
                    socket.connect(java.net.InetSocketAddress("10.0.2.2", 19397), 3000)
                    directEcho(socket, "protected-before-${UUID.randomUUID()}")
                }
                observe("post-consent bound control before VPN") {
                    afterConsentBound = directSocket()
                    directEcho(checkNotNull(afterConsentBound), "post-consent-bound-before-${UUID.randomUUID()}")
                }
            }

            // Keep the tunnel private to this scenario. Its only route is reserved
            // for benchmarking, plus the optional emulator host probe on 10.0.2.2.
            runBlocking {
                DefaultNetworkMonitor.start { underlying ->
                    if (underlying != null) platform.setUnderlyingNetworks(arrayOf(underlying))
                }
            }
            try {
                val builder = platform.Builder()
                    .setSession("Lantern peer QA")
                    .addAddress("198.18.0.1", 32)
                    .addRoute("198.18.0.2", 32)
                if (args.getString("lanternPeerRouting") == "app-default") {
                    // Match the per-app selection in production createVPNBuilder(). This
                    // still routes only the two QA addresses on the disposable emulator.
                    for (paymentApp in listOf("com.eg.android.AlipayGphone", "com.tencent.mm")) {
                        try {
                            builder.addDisallowedApplication(paymentApp)
                        } catch (_: android.content.pm.PackageManager.NameNotFoundException) {
                            // An absent app has no UID to exclude.
                        }
                    }
                } else {
                    builder.addAllowedApplication(context.packageName)
                }
                Log.i("LivePeerTrafficTest", "QA routing policy: ${args.getString("lanternPeerRouting") ?: "forced-app"}")
                if (hostEcho() != null) builder.addRoute("10.0.2.2", 32)
                checkNotNull(builder.establish()) { "Android declined to establish the test VPN" }.use {
                    waitFor("Android VPN network to appear") { hasVpn() }
                    Peerfixture.startTunnelMonitor()
                    try {
                        exchange("vpn-up")
                        checkStream("vpn-up")
                        if (hostEcho() != null) {
                            observe("post-consent protected control VPN up") {
                                directEcho(checkNotNull(protectedStream), "protected-vpn-up-${UUID.randomUUID()}")
                            }
                            observe("post-consent bound control VPN up") {
                                directEcho(checkNotNull(afterConsentBound), "post-consent-bound-up-${UUID.randomUUID()}")
                            }
                        }
                        if (args.getString("lanternPeerHandover") == "true") {
                            handover()
                            // The original physical network was withdrawn. Start on restored Wi-Fi
                            // and keep this exact stream across closing the Android TUN.
                            checkStream("restored-wifi-before-vpn-down", start = true)
                        }
                    } finally {
                        Peerfixture.stopTunnelMonitor()
                    }
                }
                waitFor("Android VPN network to disappear") { !hasVpn() }
            } finally {
                runBlocking { DefaultNetworkMonitor.stop() }
            }
            exchange("vpn-down")
            checkStream("vpn-down")
        } finally {
            protectedStream?.close()
            afterConsentBound?.close()
            directStream?.close()
            Peerfixture.stop()
        }
        assertTrue(evidenceFailures.joinToString("\n"), evidenceFailures.isEmpty())
    }

    private fun hasVpn(): Boolean = LanternApp.connectivity.allNetworks.any { network ->
        LanternApp.connectivity.getNetworkCapabilities(network)
            ?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
    }

    private fun hostEcho(): String? = args.getString("lanternPeerHostEcho")?.also { address ->
        require(address.matches(Regex("""10\.0\.2\.2:[0-9]{1,5}"""))) { "Expected the emulator host echo endpoint" }
    }

    // Preserve the first failure while collecting evidence from later, independent stages.
    private fun observe(label: String, check: () -> Unit) {
        try {
            check()
            Log.i("LivePeerTrafficTest", "PASS $label")
        } catch (failure: Throwable) {
            evidenceFailures.add("$label: $failure")
            Log.e("LivePeerTrafficTest", "FAIL $label", failure)
        }
    }

    private fun directSocket(): java.net.Socket {
        val network = checkNotNull(DefaultNetworkMonitor.defaultNetwork)
        val socket = network.socketFactory.createSocket()
        try {
            socket.soTimeout = 3000
            socket.connect(java.net.InetSocketAddress("10.0.2.2", 19397), 3000)
            return socket
        } catch (failure: Throwable) {
            socket.close()
            throw failure
        }
    }

    private fun directEcho(socket: java.net.Socket, nonce: String) {
        val bytes = nonce.toByteArray()
        socket.getOutputStream().write(bytes)
        val reply = ByteArray(bytes.size)
        java.io.DataInputStream(socket.getInputStream()).readFully(reply)
        check(bytes.contentEquals(reply)) { "direct echo differed" }
    }

    private fun checkStream(phase: String, start: Boolean = false) {
        val nonce = "ongoing-$phase-${UUID.randomUUID()}"
        observe("ongoing peer $phase") {
            val reply = if (start) Peerfixture.beginStream(nonce, hostEcho() ?: "") else Peerfixture.continueStream(nonce)
            assertEquals(nonce, reply)
        }
        if (hostEcho() != null) {
            observe("ongoing explicitly bound direct $phase") {
                if (start) {
                    directStream?.close()
                    directStream = directSocket()
                }
                directEcho(checkNotNull(directStream), "direct-$nonce")
            }
        }
    }

    private fun exchange(phase: String) {
        val nonce = "$phase-${UUID.randomUUID()}"
        val net = DefaultNetworkMonitor.defaultNetwork
        val cm = LanternApp.connectivity
        val name = net?.let(cm::getLinkProperties)?.interfaceName
        val wifi = net?.let(cm::getNetworkCapabilities)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        Log.i("LivePeerTrafficTest", "Guest dial phase=$phase physical=$net iface=$name wifi=$wifi active=${cm.activeNetwork}")
        observe("fresh local guest $phase") { assertEquals(nonce, Peerfixture.exchange(nonce)) }
        hostEcho()?.let { address ->
            // Direct control deliberately follows the peer so it cannot warm up the guest's path.
            observe("fresh host guest $phase") { assertEquals(nonce, Peerfixture.exchangeAt(nonce, address)) }
            observe("fresh explicitly bound direct $phase") {
                directSocket().use { directEcho(it, "direct-$nonce") }
            }
        }
    }

    private fun handover() {
        require(Build.HARDWARE in setOf("ranchu", "goldfish")) {
            "Network toggling is restricted to the disposable emulator"
        }
        fun transport(type: Int): Boolean = DefaultNetworkMonitor.defaultNetwork?.let { network ->
            LanternApp.connectivity.getNetworkCapabilities(network)?.hasTransport(type)
        } == true
        waitFor("initial Wi-Fi network") { transport(NetworkCapabilities.TRANSPORT_WIFI) }
        try {
            setWifi(false)
            waitFor("physical network to move to cellular") { transport(NetworkCapabilities.TRANSPORT_CELLULAR) }
            exchange("cellular-vpn-up")
        } finally {
            setWifi(true)
        }
        waitFor("physical network to return to Wi-Fi") { transport(NetworkCapabilities.TRANSPORT_WIFI) }
        exchange("wifi-restored-vpn-up")
    }

    private fun setWifi(enabled: Boolean) {
        val mode = if (enabled) "enable" else "disable"
        val fd = instrumentation.uiAutomation.executeShellCommand("svc wifi $mode")
        ParcelFileDescriptor.AutoCloseInputStream(fd).use { it.readBytes() }
    }

    private fun waitFor(description: String, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 30_000
        while (!condition() && SystemClock.elapsedRealtime() < deadline) SystemClock.sleep(100)
        assertTrue("Timed out waiting for $description", condition())
    }
}
