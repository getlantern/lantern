package org.getlantern.lantern.updater

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.Base64
import androidx.core.content.FileProvider
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.withContext
import lantern.io.utils.FlutterEvent
import org.getlantern.lantern.BuildConfig
import org.getlantern.lantern.utils.AppLogger
import org.getlantern.lantern.utils.FlutterEventStream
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
    const val DownloadRequired = "download_required"
}

object AndroidSideloadInstaller {
    private const val TAG = "A/SideloadInstaller"
    private const val TARGET_PACKAGE_NAME = "org.getlantern.lantern"
    private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    private const val DOWNLOAD_TIMEOUT_MS = 30_000

    // CI publishes this next to beta and production APKs
    // (scripts/ci/generate_update_metadata.py).
    private const val METADATA_SUFFIX = ".update.json"
    private const val METADATA_MAX_BYTES = 64 * 1024

    // Flutter hears download progress and results as this app event.
    private const val EVENT_TYPE = "sideload-update"
    private const val PROGRESS_INTERVAL_MS = 250L
    private const val IDLE_STATE = """{"phase":"idle"}"""
    private const val PARTIAL_MAX_AGE_MS = 7L * 24 * 60 * 60 * 1000

    private val flights = SingleFlight<File>(CoroutineScope(Dispatchers.IO + SupervisorJob()))

    // Last state sent to Flutter, for an engine that starts mid-download.
    @Volatile
    private var lastState = IDLE_STATE

    // The APK this process last verified, so installing it does not verify twice.
    @Volatile
    private var verified: VerifiedApk? = null

    private data class VerifiedApk(val checksum: String, val length: Long, val modified: Long)

    fun state(): String = lastState

    fun canInstall(context: Context): Boolean = !needsUnknownAppSourcePermission(context)

    /** Downloads and verifies the update; a second call for it joins the first. */
    suspend fun download(context: Context, update: AndroidSideloadUpdateRequest) {
        prepared(context.applicationContext, update).await()
    }

    /** Opens the installer for the APK this process downloaded and verified. */
    suspend fun install(
        activity: Activity,
        update: AndroidSideloadUpdateRequest,
    ): String {
        if (needsUnknownAppSourcePermission(activity)) {
            return AndroidSideloadInstallStatus.PermissionRequired
        }

        val apkFile = apkFile(activity.applicationContext)
        if (!apkFile.exists() || verified != verifiedApk(apkFile, update)) {
            return AndroidSideloadInstallStatus.DownloadRequired
        }

        withContext(Dispatchers.Main.immediate) {
            launchPackageInstaller(activity, apkFile)
        }
        return AndroidSideloadInstallStatus.InstallerStarted
    }

    /** Deletes a leftover download that is no newer than the installed app. */
    fun cleanUp(context: Context) {
        if (lastState != IDLE_STATE) return
        // A partial download nobody came back to.
        val cutoff = System.currentTimeMillis() - PARTIAL_MAX_AGE_MS
        partialFiles(updatesDir(context))
            .filter { it.lastModified() < cutoff }
            .forEach { it.delete() }
        val apkFile = apkFile(context)
        if (!apkFile.exists()) return
        val stale = runCatching {
            val archive = archivePackageInfo(context.packageManager, apkFile, flags = 0)
            archive == null || longVersionCode(archive) <=
                longVersionCode(packageInfo(context.packageManager, TARGET_PACKAGE_NAME))
        }.getOrDefault(true)
        if (stale) apkFile.delete()
    }

    private fun prepared(
        context: Context,
        update: AndroidSideloadUpdateRequest,
    ): Deferred<File> = flights.join(update.checksum) { prepare(context, update) }

    private fun prepare(context: Context, update: AndroidSideloadUpdateRequest): File {
        val apkFile = apkFile(context)
        if (apkFile.exists() && verified == verifiedApk(apkFile, update)) return apkFile
        verified = null
        try {
            val signature = downloadSignature(update.url)
            if (!isDownloaded(apkFile, update)) downloadApk(context, update)
            try {
                verifyDownloadedApk(context, apkFile, update, signature)
            } catch (e: Exception) {
                apkFile.delete()
                throw e
            }
            verified = verifiedApk(apkFile, update)
            publish("ready", update)
            return apkFile
        } catch (e: Exception) {
            publish("failed", update, error = e.localizedMessage ?: e.javaClass.simpleName)
            lastState = IDLE_STATE
            throw e
        }
    }

    private fun verifiedApk(apkFile: File, update: AndroidSideloadUpdateRequest) =
        VerifiedApk(update.checksum, apkFile.length(), apkFile.lastModified())

    private fun isDownloaded(apkFile: File, update: AndroidSideloadUpdateRequest): Boolean {
        return apkFile.exists() &&
            sha256(apkFile) == SideloadUpdateTrust.normalizeHex(update.checksum)
    }

    private fun updatesDir(context: Context) = File(context.cacheDir, "updates")

    private fun apkFile(context: Context) = File(updatesDir(context), "Lantern.apk")

    private fun partialFiles(updatesDir: File): List<File> =
        updatesDir.listFiles { file ->
            file.name.endsWith(SideloadDownloadResume.PARTIAL_SUFFIX)
        }?.toList().orEmpty()

    private fun publish(
        phase: String,
        update: AndroidSideloadUpdateRequest,
        downloaded: Long = 0,
        total: Long = -1,
        error: String? = null,
    ) {
        val state = JSONObject()
            .put("phase", phase)
            .put("url", update.url)
            .put("checksum", update.checksum)
            .put("version", update.version)
            .put("downloaded", downloaded)
            .put("total", total)
            .apply { if (error != null) put("error", error) }
            .toString()
        lastState = state
        runCatching {
            FlutterEventStream.emit(FlutterEvent().apply { type = EVENT_TYPE; message = state })
        }.onFailure { e -> AppLogger.e(TAG, "Unable to send sideload update state", e) }
    }

    private fun needsUnknownAppSourcePermission(context: Context): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
    }

    fun openInstallSettings(activity: Activity) {
        val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
            data = Uri.parse("package:${activity.packageName}")
        }
        activity.startActivity(intent)
    }

    private fun downloadApk(context: Context, update: AndroidSideloadUpdateRequest): File {
        try {
            val updatesDir = updatesDir(context)
            check(updatesDir.exists() || updatesDir.mkdirs()) {
                "Unable to create update cache directory"
            }

            val apkFile = apkFile(context)
            // An interrupted download of this update continues from its partial file.
            val resumable = SideloadDownloadResume.partialName(update.checksum)
            val partialFile = File(updatesDir, resumable ?: "Lantern.apk.part")
            partialFiles(updatesDir)
                .filter { resumable == null || it != partialFile }
                .forEach { it.delete() }

            AppLogger.d(TAG, "Downloading sideload APK from ${update.url}")
            publish("downloading", update)
            try {
                fetchApk(update, partialFile)
            } catch (e: ResumeRejected) {
                AppLogger.d(TAG, "Restarting sideload APK download: ${e.message}")
                partialFile.delete()
                fetchApk(update, partialFile)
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

    private fun fetchApk(update: AndroidSideloadUpdateRequest, partialFile: File) {
        fetch(update.url, resumeFrom = partialFile.length()) { input, kept, total ->
            FileOutputStream(partialFile, kept > 0).use { output ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                var downloaded = kept
                var lastPublished = SystemClock.elapsedRealtime()
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    output.write(buffer, 0, read)
                    downloaded += read
                    val now = SystemClock.elapsedRealtime()
                    if (now - lastPublished >= PROGRESS_INTERVAL_MS) {
                        lastPublished = now
                        publish("downloading", update, downloaded, total)
                    }
                }
            }
        }
    }

    private fun downloadSignature(apkUrl: String): ByteArray {
        try {
            val metadata = fetch(apkUrl + METADATA_SUFFIX) { input, _, _ ->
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

    // [read] gets the body, the partial bytes it continues from, and the full size.
    private fun <T> fetch(
        rawUrl: String,
        resumeFrom: Long = 0,
        read: (InputStream, Long, Long) -> T,
    ): T {
        val url = URL(rawUrl)
        require(url.protocol == "https") {
            "Android sideload update URL must use HTTPS"
        }
        val connection = (url.openConnection() as HttpURLConnection).apply {
            connectTimeout = DOWNLOAD_TIMEOUT_MS
            readTimeout = DOWNLOAD_TIMEOUT_MS
            instanceFollowRedirects = true
            requestMethod = "GET"
            if (resumeFrom > 0) {
                setRequestProperty("Range", "bytes=$resumeFrom-")
                // Byte offsets only mean something for the uncompressed file.
                setRequestProperty("Accept-Encoding", "identity")
            }
        }
        try {
            val statusCode = connection.responseCode
            val kept = SideloadDownloadResume.keptBytes(
                statusCode,
                connection.getHeaderField("Content-Range"),
                resumeFrom,
            )
            check(statusCode in 200..299) { "HTTP $statusCode" }
            val body = connection.contentLengthLong
            val total = if (body >= 0) kept + body else -1L
            return connection.inputStream.use { read(it, kept, total) }
        } finally {
            connection.disconnect()
        }
    }

    private fun verifyDownloadedApk(
        context: Context,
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
            context.packageManager,
            apkFile,
            flags = 0,
        ) ?: throw IllegalStateException("Unable to read APK package metadata")

        require(archiveInfo.packageName == TARGET_PACKAGE_NAME) {
            "APK package name ${archiveInfo.packageName} does not match $TARGET_PACKAGE_NAME"
        }

        val currentInfo = packageInfo(context.packageManager, TARGET_PACKAGE_NAME)
        val archiveVersionCode = longVersionCode(archiveInfo)
        val currentVersionCode = longVersionCode(currentInfo)
        require(archiveVersionCode > currentVersionCode) {
            "APK versionCode $archiveVersionCode is not newer than installed $currentVersionCode"
        }

        SideloadUpdateTrust.requireTrustedCertificate(
            signingCertificateSha256(context.packageManager, apkFile),
            BuildConfig.SIDELOAD_SIGNING_CERTIFICATES,
        )
    }

    private fun launchPackageInstaller(activity: Activity, apkFile: File) {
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
        val info = archivePackageInfo(
            packageManager,
            apkFile,
            SideloadUpdateTrust.archiveCertificateFlags(Build.VERSION.SDK_INT),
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
