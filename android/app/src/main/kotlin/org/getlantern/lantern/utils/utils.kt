package org.getlantern.lantern.utils

import android.Manifest
import android.app.AppOpsManager
import android.content.Context
import android.content.pm.PackageManager
import android.net.IpPrefix
import android.os.Build
import android.os.Process
import androidx.annotation.RequiresApi
import lantern.io.libbox.RoutePrefix
import org.getlantern.lantern.LanternApp
import org.getlantern.lantern.service.LanternVpnService
import java.io.File
import java.net.InetAddress
import kotlin.coroutines.Continuation

fun isServiceRunning(context: Context, serviceClass: Class<*>): Boolean {
    val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
    return manager.getRunningServices(Int.MAX_VALUE)
        .any { it.service.className == serviceClass.name }
}

fun isVPNRunning(context: Context): Boolean {
    return isServiceRunning(context, LanternVpnService::class.java)
}

/** Used to warn before connecting when Android reports that local network access is denied. */
fun hasLocalNetworkAccess(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.CINNAMON_BUN) return true
    return try {
        val permission = Manifest.permission.ACCESS_LOCAL_NETWORK
        if (context.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) return false

        // Older targets receive an implicit grant, but the app op can still deny access.
        val op = AppOpsManager.permissionToOp(permission) ?: return true
        val appOps = context.getSystemService(AppOpsManager::class.java) ?: return true
        val mode = appOps.checkOpNoThrow(op, Process.myUid(), context.packageName)
        mode != AppOpsManager.MODE_IGNORED && mode != AppOpsManager.MODE_ERRORED
    } catch (e: RuntimeException) {
        AppLogger.w("LocalNetwork", "Unable to check local network permission", e)
        true
    }
}

@RequiresApi(Build.VERSION_CODES.TIRAMISU)
fun RoutePrefix.toIpPrefix() = IpPrefix(InetAddress.getByName(address()), prefix())


fun setupDirs() {
    initConfigDir()
    logDir()
}

fun initConfigDir(): String {
    val dir = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        File(LanternApp.application.dataDir, ".lantern")
    } else {
        File(LanternApp.application.filesDir, ".lantern")
    }

    if (dir.exists()) {
        return dir.absolutePath
    }
    val success = dir.mkdir()
    if (!success) {
        throw Exception("Failed to create config directory")
    }
    AppLogger.d("Paths", "Created config directory ${dir.absolutePath}")
    return dir.absolutePath
}

fun logDir(): String {
    val dir = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        File(LanternApp.application.dataDir, ".lantern/logs")
    } else {
        File(LanternApp.application.filesDir, ".lantern/logs")
    }

    if (dir.exists()) {
        return dir.absolutePath
    }
    val success = dir.mkdir()
    if (!success) {
        throw Exception("Failed to create logs directory")
    }
    AppLogger.d("Paths", "Created config directory ${dir.absolutePath}")
    return dir.absolutePath
}

fun isTelemetryEnabled(): Boolean {
    val telemetryConsentFile = File(initConfigDir(),".telemetry_enabled")
    return  telemetryConsentFile.exists()
}

fun getRadianceEnv(): String {
    val envFile = File(initConfigDir(), ".radiance_env")
    return try {
        if (envFile.exists()) "stage" else "prod"
    } catch (e: Exception) {
        "prod"
    }
}


fun <T> Continuation<T>.tryResume(value: T) {
    try {
        resumeWith(Result.success(value))
    } catch (ignored: IllegalStateException) {
    }
}

fun <T> Continuation<T>.tryResumeWithException(exception: Throwable) {
    try {
        resumeWith(Result.failure(exception))
    } catch (ignored: IllegalStateException) {
    }
}
