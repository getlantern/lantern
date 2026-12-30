package org.getlantern.lantern.updater

import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Base64
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.getlantern.lantern.BuildConfig
import org.getlantern.lantern.MainActivity
import org.getlantern.lantern.utils.AppLogger
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

data class AndroidSideloadUpdateRequest(
    val url: String,
    val checksum: String,
    val version: String,
)

object AndroidSideloadInstallStatus {
    const val InstallerStarted = "installer_started"
    const val PermissionRequired = "permission_required"
}

object AndroidSideloadInstaller {
    private const val TAG = "A/SideloadInstaller"
    private const val TARGET_PACKAGE_NAME = "org.getlantern.lantern"
    private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    private const val DOWNLOAD_TIMEOUT_MS = 30_000

    // CI publishes this next to every APK (scripts/ci/generate_update_metadata.py).
    private const val METADATA_SUFFIX = ".update.json"
    private const val METADATA_MAX_BYTES = 64 * 1024

    suspend fun install(
        activity: MainActivity,
        update: AndroidSideloadUpdateRequest,
    ): String {
        if (needsUnknownAppSourcePermission(activity)) {
            withContext(Dispatchers.Main.immediate) {
                openUnknownAppSourceSettings(activity)
            }
            return AndroidSideloadInstallStatus.PermissionRequired
        }

        val apkFile = withContext(Dispatchers.IO) {
            val signature = downloadSignature(update.url)
            val file = downloadApk(activity, update.url)
            verifyDownloadedApk(activity, file, update, signature)
            file
        }

        withContext(Dispatchers.Main.immediate) {
            launchPackageInstaller(activity, apkFile)
        }
        return AndroidSideloadInstallStatus.InstallerStarted
    }

    private fun needsUnknownAppSourcePermission(activity: MainActivity): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !activity.packageManager.canRequestPackageInstalls()
    }

    private fun openUnknownAppSourceSettings(activity: MainActivity) {
        val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
            data = Uri.parse("package:${activity.packageName}")
        }
        activity.startActivity(intent)
    }

    private fun downloadApk(activity: MainActivity, rawUrl: String): File {
        try {
            val updatesDir = File(activity.cacheDir, "updates")
            check(updatesDir.exists() || updatesDir.mkdirs()) {
                "Unable to create update cache directory"
            }

            val partialFile = File(updatesDir, "Lantern.apk.part")
            val apkFile = File(updatesDir, "Lantern.apk")
            if (partialFile.exists()) partialFile.delete()

            AppLogger.d(TAG, "Downloading sideload APK from $rawUrl")
            fetch(rawUrl) { input ->
                FileOutputStream(partialFile).use { output ->
                    input.copyTo(output)
                }
            }

            if (apkFile.exists()) apkFile.delete()
            check(partialFile.renameTo(apkFile)) {
                "Unable to finalize APK download"
            }

            return apkFile
        } catch (e: Exception) {
            val reason = e.localizedMessage ?: e.javaClass.simpleName
            throw IllegalStateException("APK download failed: $reason", e)
        }
    }

    private fun downloadSignature(apkUrl: String): ByteArray {
        try {
            val metadata = fetch(apkUrl + METADATA_SUFFIX) { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    output.write(buffer, 0, read)
                    check(output.size() <= METADATA_MAX_BYTES) { "metadata is too large" }
                }
                JSONObject(output.toString("UTF-8"))
            }
            return Base64.decode(metadata.getString("android_update_signature"), Base64.DEFAULT)
        } catch (e: Exception) {
            val reason = e.localizedMessage ?: e.javaClass.simpleName
            throw IllegalStateException("Update signature download failed: $reason", e)
        }
    }

    private fun <T> fetch(rawUrl: String, read: (InputStream) -> T): T {
        val url = URL(rawUrl)
        require(url.protocol == "https") {
            "Android sideload update URL must use HTTPS"
        }
        val connection = (url.openConnection() as HttpURLConnection).apply {
            connectTimeout = DOWNLOAD_TIMEOUT_MS
            readTimeout = DOWNLOAD_TIMEOUT_MS
            instanceFollowRedirects = true
            requestMethod = "GET"
        }
        try {
            val statusCode = connection.responseCode
            check(statusCode in 200..299) { "HTTP $statusCode" }
            return connection.inputStream.use(read)
        } finally {
            connection.disconnect()
        }
    }

    private fun verifyDownloadedApk(
        activity: MainActivity,
        apkFile: File,
        update: AndroidSideloadUpdateRequest,
        signature: ByteArray,
    ) {
        require(update.checksum.isNotBlank()) {
            "Update response missing APK SHA256 checksum"
        }

        val expectedChecksum = SideloadUpdateTrust.normalizeHex(update.checksum)
        val actualChecksum = sha256(apkFile)
        require(actualChecksum == expectedChecksum) {
            "APK checksum mismatch"
        }

        SideloadUpdateTrust.requireValidSignature(
            apkFile,
            signature,
            SideloadUpdateTrust.splitList(BuildConfig.SIDELOAD_UPDATE_PUBLIC_KEYS)
                .map { Base64.decode(it, Base64.DEFAULT) },
        )

        val archiveInfo = archivePackageInfo(
            activity.packageManager,
            apkFile,
            flags = 0,
        ) ?: throw IllegalStateException("Unable to read APK package metadata")

        require(archiveInfo.packageName == TARGET_PACKAGE_NAME) {
            "APK package name ${archiveInfo.packageName} does not match $TARGET_PACKAGE_NAME"
        }

        val currentInfo = packageInfo(activity.packageManager, TARGET_PACKAGE_NAME)
        val archiveVersionCode = longVersionCode(archiveInfo)
        val currentVersionCode = longVersionCode(currentInfo)
        require(archiveVersionCode > currentVersionCode) {
            "APK versionCode $archiveVersionCode is not newer than installed $currentVersionCode"
        }

        SideloadUpdateTrust.requireTrustedCertificate(
            signingCertificateSha256(activity.packageManager, apkFile),
            BuildConfig.SIDELOAD_SIGNING_CERTIFICATES,
        )
    }

    private fun launchPackageInstaller(activity: MainActivity, apkFile: File) {
        val uri = FileProvider.getUriForFile(
            activity,
            "${BuildConfig.APPLICATION_ID}.fileProvider",
            apkFile,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        activity.startActivity(intent)
    }

    private fun signingCertificateSha256(
        packageManager: PackageManager,
        apkFile: File,
    ): String {
        @Suppress("DEPRECATION")
        val signatureFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // Android 9 and 10 only read an archive's certificates for GET_SIGNATURES.
            PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES
        } else {
            PackageManager.GET_SIGNATURES
        }
        val info = archivePackageInfo(
            packageManager,
            apkFile,
            signatureFlags,
        ) ?: throw IllegalStateException("Unable to read APK signing metadata")

        val signatures: Array<Signature>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = info.signingInfo
                ?: throw IllegalStateException("No APK signing info found")
            signingInfo.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            info.signatures
        }

        require(signatures != null && signatures.size == 1) {
            "Expected exactly one APK signing certificate, found ${signatures?.size ?: 0}"
        }
        return sha256(signatures.single().toByteArray())
    }

    @Suppress("DEPRECATION")
    private fun archivePackageInfo(
        packageManager: PackageManager,
        apkFile: File,
        flags: Int,
    ): PackageInfo? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageArchiveInfo(
                apkFile.absolutePath,
                PackageManager.PackageInfoFlags.of(flags.toLong()),
            )
        } else {
            packageManager.getPackageArchiveInfo(apkFile.absolutePath, flags)
        }
    }

    @Suppress("DEPRECATION")
    private fun packageInfo(packageManager: PackageManager, packageName: String): PackageInfo {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0L))
        } else {
            packageManager.getPackageInfo(packageName, 0)
        }
    }

    @Suppress("DEPRECATION")
    private fun longVersionCode(info: PackageInfo): Long {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().toHex()
    }

    private fun sha256(bytes: ByteArray): String {
        return MessageDigest.getInstance("SHA-256").digest(bytes).toHex()
    }

    private fun ByteArray.toHex(): String =
        joinToString(separator = "") { byte -> "%02x".format(byte) }
}
