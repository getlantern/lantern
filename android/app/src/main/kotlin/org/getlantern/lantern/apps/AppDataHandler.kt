package org.getlantern.lantern.apps

import android.content.*
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.graphics.*
import android.net.Uri
import android.os.Build
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import org.getlantern.lantern.utils.AppLogger
import java.util.Locale
import kotlin.Any
import kotlin.Boolean
import kotlin.Exception
import kotlin.Int
import kotlin.Number
import kotlin.String
import kotlin.Suppress
import kotlin.apply
import kotlin.collections.Map
import kotlin.collections.distinctBy
import kotlin.collections.emptyList
import kotlin.collections.filter
import kotlin.collections.forEach
import kotlin.collections.get
import kotlin.collections.listOf
import kotlin.collections.mapNotNull
import kotlin.collections.mapOf
import kotlin.collections.minus
import kotlin.collections.sortedBy
import kotlin.collections.toMap
import kotlin.collections.toSet
import kotlin.getOrDefault
import kotlin.let
import kotlin.minus
import kotlin.onFailure
import kotlin.runCatching
import kotlin.sequences.distinctBy
import kotlin.sequences.filter
import kotlin.sequences.mapNotNull
import kotlin.sequences.minus
import kotlin.sequences.sortedBy
import kotlin.sequences.toSet
import kotlin.text.chunked
import kotlin.text.filter
import kotlin.text.lowercase
import kotlin.text.map
import kotlin.text.mapNotNull
import kotlin.text.toSet
import kotlin.to
import kotlin.toString

internal class AppDataHandler(
    private val appCtx: Context
) : EventChannel.StreamHandler {

    companion object {
        private const val TAG = "AppDataHandler"
        private const val MAX_BATCH = 50
        private const val ICON_BATCH = 20
        private const val CACHE_DIR = "app_icons"
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var job: Job? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        var sizePx = 96
        var densityDpi = appCtx.resources.displayMetrics.densityDpi

        try {
            if (arguments is Map<*, *>) {
                (arguments["sizePx"] as? Number)?.toInt()?.let { sizePx = it.coerceAtLeast(16) }
                (arguments["densityDpi"] as? Number)?.toInt()?.let { densityDpi = it }
            }
        } catch (e: Exception) {
            AppLogger.w(TAG, "Failed to parse app stream", e)
        }

        job = packageFlow(sizePx, densityDpi)
            .onEach { payload -> events?.success(payload) }
            .catch { e -> AppLogger.w(TAG, "app_stream flow error", e) }
            .launchIn(scope)
    }

    override fun onCancel(arguments: Any?) {
        job?.cancel()
        job = null
    }

    fun dispose() = onCancel(null)

    /**
     * Cold flow that streams installed app updates to Flutter
     */
    private fun packageFlow(sizePx: Int, dpi: Int) = callbackFlow<Map<String, Any?>> {
        val pm = appCtx.packageManager

        // initial snapshot
        launch(Dispatchers.IO) {
            try {
                val lanternPkg = appCtx.packageName
                val launchables = pm.queryIntentActivities(
                    Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER),
                    PackageManager.MATCH_ALL
                )
                val browsers = browserPackages(pm)

                val entries = launchables.mapNotNull { ri ->
                    val pkg = ri.activityInfo?.packageName ?: return@mapNotNull null
                    if (AppFilters.shouldSkip(pkg, lanternPkg)) return@mapNotNull null
                    val label = runCatching { ri.loadLabel(pm).toString() }.getOrDefault(pkg)
                    val lastUpdate = runCatching { pm.getPackageInfoCompat(pkg).lastUpdateTime }.getOrDefault(0L)
                    AppData(pkg, label, lastUpdate, appPath = "", isBrowser = pkg in browsers)
                }
                    .plus(AppFilters.NO_LAUNCHER_INCLUDE.mapNotNull { buildIfInstalled(pm, it) })
                    .distinctBy { it.packageName }
                    .sortedBy { it.label.lowercase(Locale.getDefault()) }

                val cached = entries.filter { it.hasCachedIcon(appCtx, sizePx, dpi) }
                val missing = entries - cached.toSet()

                // Send snapshot
                (cached + missing)
                    .map { it.withIconPathIfCached(appCtx, sizePx, dpi) }
                    .chunked(MAX_BATCH)
                    .forEach { batch ->
                        trySend(mapOf(
                            "type" to "snapshot",
                            "items" to batch.map { it.toMap() },
                            "removed" to emptyList<String>()
                        ))
                    }

                // Assemble missing icons; emit iconReady for each whenever they land
                val dispatcher = Dispatchers.IO.limitedParallelism(4)
                // One event per batch; an event per icon rebuilds the whole list each time.
                missing.chunked(ICON_BATCH).forEach { chunk ->
                    val ready = chunk.map { wire ->
                        async(dispatcher) {
                            IconCache.getOrCreate(
                                appCtx,
                                wire.packageName,
                                wire.lastUpdateTime,
                                sizePx,
                                dpi,
                            )?.let { path -> wire.copy(iconPath = path).toMap() }
                        }
                    }.awaitAll().filterNotNull()
                    if (ready.isNotEmpty()) {
                        trySend(mapOf(
                            "type" to "iconReady",
                            "items" to ready,
                            "removed" to emptyList<String>()
                        ))
                    }
                }
            } catch (e: Exception) {
                AppLogger.w(TAG, "snapshot build failed", e)
            }
        }

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.data?.scheme != "package") return
                val pkg = intent.data?.schemeSpecificPart ?: return

                when (intent.action) {
                    Intent.ACTION_PACKAGE_REMOVED -> {
                        val replacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false)
                        if (!replacing) trySend(mapOf(
                            "type" to "delta",
                            "items" to emptyList<Map<String, Any?>>(),
                            "removed" to listOf(pkg)
                        ))
                    }

                    Intent.ACTION_PACKAGE_ADDED,
                    Intent.ACTION_PACKAGE_CHANGED,
                    Intent.ACTION_PACKAGE_REPLACED -> {
                        launch(Dispatchers.IO) {
                            try {
                                val wire = buildIfLaunchable(pm, pkg) ?: return@launch
                                trySend(mapOf(
                                    "type" to "delta",
                                    "items" to listOf(wire.withIconPathIfCached(appCtx, sizePx, dpi).toMap()),
                                    "removed" to emptyList<String>()
                                ))
                                if (!wire.hasCachedIcon(appCtx, sizePx, dpi)) {
                                    IconCache.getOrCreate(appCtx, pkg, wire.lastUpdateTime, sizePx, dpi)?.let { path ->
                                        trySend(mapOf(
                                            "type" to "iconReady",
                                            "items" to listOf(wire.copy(iconPath = path).toMap()),
                                            "removed" to emptyList<String>()
                                        ))
                                    }
                                }
                            } catch (e: Exception) {
                                AppLogger.w(TAG, "delta emit failed for $pkg", e)
                            }
                        }
                    }
                }
            }
        }

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_PACKAGE_ADDED)
            addAction(Intent.ACTION_PACKAGE_REMOVED)
            addAction(Intent.ACTION_PACKAGE_CHANGED)
            addAction(Intent.ACTION_PACKAGE_REPLACED)
            addDataScheme("package")
        }
        ContextCompat.registerReceiver(appCtx, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)

        awaitClose {
            runCatching { appCtx.unregisterReceiver(receiver) }
                .onFailure { e -> AppLogger.w(TAG, "unregister app_stream receiver failed", e) }
        }
    }

    private fun buildIfLaunchable(pm: PackageManager, pkg: String): AppData? {
        if (AppFilters.shouldSkip(pkg, appCtx.packageName)) return null
        if (pkg in AppFilters.NO_LAUNCHER_INCLUDE) return buildIfInstalled(pm, pkg)
        pm.getLaunchIntentForPackage(pkg) ?: return null
        return buildIfInstalled(pm, pkg)
    }

    private fun buildIfInstalled(pm: PackageManager, pkg: String): AppData? {
        val info = runCatching { pm.getApplicationInfo(pkg, 0) }.getOrNull() ?: return null
        val label = runCatching { pm.getApplicationLabel(info).toString() }.getOrDefault(pkg)
        val lastUpdate = runCatching { pm.getPackageInfoCompat(pkg).lastUpdateTime }.getOrDefault(0L)
        return AppData(pkg, label, lastUpdate, appPath = "", isBrowser = pkg in browserPackages(pm))
    }

    /**
     * Packages that register themselves as http(s) handlers — i.e. browsers.
     * Dynamic per device, so any installed browser is detected, not just a
     * hardcoded list of the common ones.
     */
    private fun browserPackages(pm: PackageManager): Set<String> = runCatching {
        // Query both schemes: an app registering only https would otherwise
        // slip through with isBrowser = false.
        listOf("http", "https").flatMap { scheme ->
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse("$scheme://example.com"))
                .addCategory(Intent.CATEGORY_BROWSABLE)
            pm.queryIntentActivities(intent, PackageManager.MATCH_ALL)
        }
            .mapNotNull { it.activityInfo?.packageName }
            .toSet()
    }.getOrDefault(emptySet())

    private fun isSystemApp(pm: PackageManager, pkg: String): Boolean = runCatching {
        val ai = pm.getApplicationInfo(pkg, 0)
        (ai.flags and ApplicationInfo.FLAG_SYSTEM) != 0 ||
        (ai.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
    }.getOrDefault(false)

    private fun PackageManager.getPackageInfoCompat(pkg: String): PackageInfo =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
            getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
        else
            @Suppress("DEPRECATION") getPackageInfo(pkg, 0)
}