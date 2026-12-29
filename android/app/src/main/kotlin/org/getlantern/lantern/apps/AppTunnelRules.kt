package org.getlantern.lantern.apps

import kotlinx.coroutines.delay

/** Per-app rules for the VpnService builder; Android accepts only one kind per tunnel. */
internal sealed class AppTunnelRules {
    abstract val packages: Set<String>

    /** These apps stay outside the VPN; every other app is captured. */
    data class Disallow(override val packages: Set<String>) : AppTunnelRules()

    /** Only these apps are captured by the VPN. */
    data class AllowOnly(override val packages: Set<String>) : AppTunnelRules()

    /** Android routes by UID. Reinstalling a package can change its UID. */
    data class Snapshot(val rules: AppTunnelRules, val uids: Map<String, Int>)

    /** Keep the installed packages and their UIDs as they were when building the tunnel. */
    fun resolve(uidOf: (String) -> Int?): Snapshot {
        val installed = buildMap {
            for (pkg in packages) {
                uidOf(pkg)?.let { put(pkg, it) }
            }
        }
        val rules = when (this) {
            is Disallow -> Disallow(installed.keys)
            is AllowOnly -> AllowOnly(installed.keys)
        }
        return Snapshot(rules, installed)
    }

    companion object {
        const val POLICY_INCLUDE = "include"

        val DEFAULT = Disallow(AppFilters.TUNNEL_BYPASS)

        /** A transient state read failure must not consume the only notification for an edit. */
        suspend fun readWithRetry(load: () -> AppTunnelRules?): AppTunnelRules? {
            load()?.let { return it }
            delay(250)
            return load()
        }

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
