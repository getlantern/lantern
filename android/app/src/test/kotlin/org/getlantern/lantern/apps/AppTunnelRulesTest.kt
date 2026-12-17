package org.getlantern.lantern.apps

import org.junit.Assert.assertEquals
import org.junit.Test

class AppTunnelRulesTest {
    private val ownPkg = "org.getlantern.lantern"
    private val auto = "com.google.android.projection.gearhead"

    private fun rules(
        enabled: Boolean = true,
        policy: String = "exclude",
        packages: Set<String> = setOf(auto),
        capturesAllApps: Boolean = false,
    ) = AppTunnelRules.from(enabled, policy, packages, capturesAllApps, ownPkg)

    @Test
    fun disabledKeepsOnlyTheBypassApps() {
        assertEquals(AppTunnelRules.DEFAULT, rules(enabled = false))
    }

    @Test
    fun emptySelectionKeepsOnlyTheBypassApps() {
        assertEquals(AppTunnelRules.DEFAULT, rules(packages = emptySet()))
        assertEquals(AppTunnelRules.DEFAULT, rules(policy = "include", packages = emptySet()))
    }

    @Test
    fun excludeDisallowsSelectedAndBypassApps() {
        assertEquals(
            AppTunnelRules.Disallow(AppFilters.TUNNEL_BYPASS + auto),
            rules(capturesAllApps = true),
        )
    }

    @Test
    fun includeAllowsOnlySelectedApps() {
        assertEquals(
            AppTunnelRules.AllowOnly(setOf("com.example.app")),
            rules(policy = "include", packages = setOf("com.example.app", ownPkg, "com.tencent.mm")),
        )
    }

    @Test
    fun includeWithWebsitesStillCapturesEveryApp() {
        assertEquals(
            AppTunnelRules.DEFAULT,
            rules(policy = "include", packages = setOf("com.example.app"), capturesAllApps = true),
        )
    }

    @Test
    fun installedOnlyDropsMissingPackages() {
        val installed = setOf("com.example.app")
        assertEquals(
            AppTunnelRules.AllowOnly(installed),
            AppTunnelRules.AllowOnly(installed + "com.example.gone").installedOnly(installed::contains),
        )
        assertEquals(
            AppTunnelRules.Disallow(installed),
            AppTunnelRules.Disallow(AppFilters.TUNNEL_BYPASS + installed).installedOnly(installed::contains),
        )
    }

    @Test
    fun unknownPolicyIsTreatedAsExclude() {
        assertEquals(AppTunnelRules.Disallow(AppFilters.TUNNEL_BYPASS + auto), rules(policy = ""))
    }
}
