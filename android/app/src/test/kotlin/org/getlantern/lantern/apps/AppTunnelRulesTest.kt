package org.getlantern.lantern.apps

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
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
    fun resolveDropsMissingPackages() {
        val installed = mapOf("com.example.app" to 10001)
        assertEquals(
            AppTunnelRules.AllowOnly(installed.keys),
            AppTunnelRules.AllowOnly(installed.keys + "com.example.gone").resolve(installed::get).rules,
        )
        assertEquals(
            AppTunnelRules.Disallow(installed.keys),
            AppTunnelRules.Disallow(AppFilters.TUNNEL_BYPASS + installed.keys).resolve(installed::get).rules,
        )
    }

    @Test
    fun installingOrRemovingTheOnlySelectedAppChangesTheSnapshot() {
        val selection = rules(policy = "include")
        val missing = selection.resolve { null }
        assertEquals(AppTunnelRules.AllowOnly(emptySet()), missing.rules)
        assertNotEquals(missing, selection.resolve { 10001 })
    }

    @Test
    fun reinstallChangesTheSnapshotOnlyWhenTheUidChanges() {
        for (selection in listOf(rules(), rules(policy = "include"))) {
            val installed = mutableMapOf(auto to 10001)
            val applied = selection.resolve(installed::get)
            assertEquals(applied, selection.resolve(installed::get))

            installed[auto] = 10002
            assertNotEquals(applied, selection.resolve(installed::get))
        }
    }

    @Test
    fun retriesTransientReadOnceAndKeepsPersistentFailuresBounded() = runBlocking {
        var reads = 0
        val recovered = AppTunnelRules.readWithRetry {
            if (++reads == 1) null else rules()
        }
        assertEquals(rules(), recovered)
        assertEquals(2, reads)

        reads = 0
        assertNull(AppTunnelRules.readWithRetry {
            reads++
            null
        })
        assertEquals(2, reads)
    }

    @Test
    fun unknownPolicyIsTreatedAsExclude() {
        assertEquals(AppTunnelRules.Disallow(AppFilters.TUNNEL_BYPASS + auto), rules(policy = ""))
    }
}
