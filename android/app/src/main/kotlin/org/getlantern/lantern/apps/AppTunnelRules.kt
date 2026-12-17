package org.getlantern.lantern.apps

/** Per-app rules for the VpnService builder; Android accepts only one kind per tunnel. */
internal sealed class AppTunnelRules {
    /** These apps stay outside the VPN; every other app is captured. */
    data class Disallow(val packages: Set<String>) : AppTunnelRules()

    /** Only these apps are captured by the VPN. */
    data class AllowOnly(val packages: Set<String>) : AppTunnelRules()

    /** Drops packages that aren't installed, so equal rules build the same tunnel. */
    fun installedOnly(isInstalled: (String) -> Boolean): AppTunnelRules = when (this) {
        is Disallow -> Disallow(packages.filter(isInstalled).toSet())
        is AllowOnly -> AllowOnly(packages.filter(isInstalled).toSet())
    }

    companion object {
        const val POLICY_INCLUDE = "include"

        val DEFAULT = Disallow(AppFilters.TUNNEL_BYPASS)

        /**
         * [capturesAllApps] is true when a filter other than an exact package
         * (a website, a package regex) is set, since those match traffic from any app.
         */
        fun from(
            enabled: Boolean,
            policy: String,
            packages: Set<String>,
            capturesAllApps: Boolean,
            ownPackage: String,
        ): AppTunnelRules {
            val selected = packages - AppFilters.TUNNEL_BYPASS - ownPackage
            if (!enabled || selected.isEmpty()) return DEFAULT
            if (policy != POLICY_INCLUDE) return Disallow(AppFilters.TUNNEL_BYPASS + selected)
            // Include-only websites must still be proxied for apps that aren't selected.
            return if (capturesAllApps) DEFAULT else AllowOnly(selected)
        }
    }
}
