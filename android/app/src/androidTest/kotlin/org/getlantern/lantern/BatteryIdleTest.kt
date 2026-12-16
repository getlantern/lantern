package org.getlantern.lantern

import android.content.Intent
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.ActivityTestRule
import androidx.test.runner.AndroidJUnit4
import lantern.io.mobile.Mobile
import org.getlantern.lantern.service.LanternVpnService
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/**
 * Idles connected for one androidbatt window and leaves a run directory in
 * [RUN_DIR] for `androidbatt analyze`; see tools/androidbatt.
 */
@RunWith(AndroidJUnit4::class)
class BatteryIdleTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext

    @JvmField
    @Rule
    val activity = ActivityTestRule(MainActivity::class.java, true, false)

    @Test
    fun idleWindow() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.getString("class") == javaClass.name)
        grantVpnConsent()
        grantNotificationPermission()
        activity.launchActivity(Intent())
        start(LanternVpnService.ACTION_START_RADIANCE)
        await("Radiance ready") { Mobile.isRadianceConnected() }
        start(LanternVpnService.ACTION_START_VPN)
        await("VPN connected") { Mobile.isVPNConnected() }

        // The shell user can read the app's external files, and collects there
        // so this process does nothing during the window but wait.
        val script = File(context.getExternalFilesDir(null), "androidbatt-collect.sh")
        instrumentation.context.assets.open(script.name).use { input ->
            script.outputStream().use { input.copyTo(it) }
        }
        val settle = args.getString("batterySettleS") ?: "180"
        val window = args.getString("batteryWindowS") ?: "1800"
        shell("sh ${script.path} ${context.packageName} $settle $window $RUN_DIR")
        // The script writes meta.json last.
        assertTrue("collection did not finish", shell("ls $RUN_DIR").contains("meta.json"))
    }

    private fun start(action: String) {
        context.startService(Intent(context, LanternVpnService::class.java).setAction(action))
    }

    private fun shell(command: String): String {
        val out = instrumentation.uiAutomation.executeShellCommand(command)
        return ParcelFileDescriptor.AutoCloseInputStream(out).use { it.readBytes().decodeToString() }
    }

    private fun await(description: String, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        while (SystemClock.elapsedRealtime() < deadline) {
            if (condition()) return
            SystemClock.sleep(250)
        }
        throw AssertionError("Timed out waiting for $description")
    }

    private companion object {
        const val RUN_DIR = "/sdcard/androidbatt-run"
    }
}
