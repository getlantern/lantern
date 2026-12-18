package org.getlantern.lantern

import android.Manifest
import android.content.Intent
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.util.Patterns
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.ActivityTestRule
import androidx.test.runner.AndroidJUnit4
import lantern.io.mobile.Mobile
import org.getlantern.lantern.handler.SplitTunnelEdits
import org.getlantern.lantern.service.LanternVpnService
import org.junit.After
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class SplitTunnelCaptureTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val probePackage = instrumentation.context.packageName
    private val edits = SplitTunnelEdits { LanternVpnService.onSplitTunnelChanged() }
    private var selected = false
    private var smartRouting = false

    @JvmField
    @Rule
    val activity = ActivityTestRule(MainActivity::class.java, true, false)

    @Before
    fun prepare() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("class") == javaClass.name)
        selected = true
        val consent = instrumentation.uiAutomation.executeShellCommand("appops set ${context.packageName} ACTIVATE_VPN allow")
        ParcelFileDescriptor.AutoCloseInputStream(consent).use { it.readBytes() }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            instrumentation.uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        }
        activity.launchActivity(Intent())
        context.startService(Intent(context, LanternVpnService::class.java).setAction(LanternVpnService.ACTION_START_RADIANCE))
        await("Radiance ready") { Mobile.isRadianceConnected() }
        smartRouting = Mobile.isSmartRoutingEnabled()
        Mobile.setSmartRoutingEnabled(false)
        Mobile.setSplitTunnelingEnabled(false)
        resetSplitTunnel()
    }

    @After
    fun cleanup() {
        if (!selected || !Mobile.isRadianceConnected()) return
        try {
            Mobile.stopVPN()
            context.startService(Intent(context, LanternVpnService::class.java).setAction(LanternVpnService.ACTION_STOP_VPN))
            await("VPN disconnected") { !Mobile.isVPNConnected() }
        } finally {
            Mobile.setSplitTunnelingEnabled(false)
            resetSplitTunnel()
            Mobile.setSmartRoutingEnabled(smartRouting)
        }
    }

    // App bypass keeps the probe outside the VPN. Website bypass still uses the VPN network.
    @Test(timeout = 300_000)
    fun appAndWebsiteRouting() {
        directIP = probe("direct IP before connecting") { _, vpn -> !vpn }
        Mobile.addSplitTunnelItem("packageName", probePackage)
        Mobile.setSplitTunnelingEnabled(true)
        context.startService(Intent(context, LanternVpnService::class.java).setAction(LanternVpnService.ACTION_START_VPN))
        await("VPN connected") { Mobile.isVPNConnected() }
        assertOutsideVpn()

        edits.write { Mobile.switchSplitTunnelPolicy("include") }
        assertProxied() // nothing selected yet
        edits.write { Mobile.addSplitTunnelItem("packageName", "org.getlantern.split.smoke.missing") }
        assertOutsideVpn()
        edits.write { Mobile.addSplitTunnelItem("packageName", probePackage) }
        assertProxied()
        edits.write { Mobile.removeSplitTunnelItem("packageName", probePackage) }
        assertOutsideVpn()

        edits.write { Mobile.addSplitTunnelItem("domainSuffix", "api.ipify.org") }
        assertProxied()
        edits.write { Mobile.addSplitTunnelItem("domainSuffix", "example.com") }
        assertProxied()

        // A website bypass exits through Lantern's protected socket, which can have a
        // different public IP from an app outside the VPN. Measure it with only example.com included.
        edits.write { Mobile.removeSplitTunnelItem("domainSuffix", "api.ipify.org") }
        val websiteDirectIP = probe("unselected website routed directly", confirm = true) { ip, vpn ->
            vpn && ip !in proxyIPs
        }
        edits.write { Mobile.removeSplitTunnelItem("domainSuffix", "example.com") }
        assertOutsideVpn()

        edits.write { Mobile.switchSplitTunnelPolicy("exclude") }
        assertOutsideVpn() // the bypass list is back
        edits.write { Mobile.clearSplitTunnelApps() }
        assertProxied(websiteDirectIP)
        edits.write { Mobile.addSplitTunnelItem("domainSuffix", "api.ipify.org") }
        probe("website bypass") { ip, vpn -> vpn && ip == websiteDirectIP }
        edits.write { Mobile.removeSplitTunnelItem("domainSuffix", "api.ipify.org") }
        assertProxied(websiteDirectIP)
    }

    // Each mode keeps its own lists, so this empties both and ends in bypass.
    private fun resetSplitTunnel() {
        for (policy in listOf("include", "exclude")) {
            clearSelections()
            Mobile.switchSplitTunnelPolicy(policy)
        }
        clearSelections()
    }

    private fun clearSelections() {
        Mobile.clearSplitTunnelApps()
        Mobile.removeSplitTunnelItem("domainSuffix", "api.ipify.org")
        Mobile.removeSplitTunnelItem("domainSuffix", "example.com")
    }

    private lateinit var directIP: String
    private val proxyIPs = mutableSetOf<String>()

    // A brief gap during reconnect must not count as a successful app bypass.
    private fun assertOutsideVpn() = probe("app outside VPN", confirm = true) { ip, vpn ->
        !vpn && ip == directIP
    }

    private fun assertProxied(websiteDirectIP: String? = null) = probe("proxy exit") { ip, vpn ->
        vpn && ip != directIP && ip != websiteDirectIP
    }.also { proxyIPs.add(it) }

    // Retries until the probe agrees; a probe error during a VPN transition is not a result.
    private fun probe(
        description: String,
        confirm: Boolean = false,
        expected: (ip: String, vpn: Boolean) -> Boolean,
    ): String {
        var previousMatch: String? = null
        var result = emptyMap<String, Any?>()
        var exit = ""
        await(description, { "last probe: $result" }) {
            // A bypass needs two matching exits with the VPN up throughout both requests.
            val connected = !confirm || Mobile.isVPNConnected()
            result = probePublicIp(context, probePackage)
            exit = result[PublicIpProbeService.IP] as? String ?: ""
            val matches = connected && result[PublicIpProbeService.ERROR] == null &&
                Patterns.IP_ADDRESS.matcher(exit).matches() &&
                expected(exit, result[PublicIpProbeService.VPN] == true) &&
                (!confirm || Mobile.isVPNConnected())
            val accepted = matches && (!confirm || previousMatch == exit)
            previousMatch = if (matches) exit else null
            accepted
        }
        return exit
    }

    private fun await(description: String, detail: () -> String = { "" }, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        while (SystemClock.elapsedRealtime() < deadline) {
            if (condition()) return
            SystemClock.sleep(250)
        }
        throw AssertionError("Timed out waiting for $description ${detail()}".trim())
    }
}
