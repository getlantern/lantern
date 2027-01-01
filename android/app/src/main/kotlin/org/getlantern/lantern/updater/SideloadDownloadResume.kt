package org.getlantern.lantern.updater

import java.net.HttpURLConnection

/** The server would not continue the partial download, so it must start over. */
internal class ResumeRejected(message: String) : IllegalStateException(message)

/** Decides how an interrupted APK download continues. */
internal object SideloadDownloadResume {
    const val PARTIAL_SUFFIX = ".apk.part"

    private val sha256Hex = Regex("[0-9a-f]{64}")

    /** The partial file for this update, or null when its checksum cannot name one. */
    fun partialName(checksum: String): String? {
        val hex = SideloadUpdateTrust.normalizeHex(checksum)
        return if (sha256Hex.matches(hex)) "Lantern-$hex$PARTIAL_SUFFIX" else null
    }

    /** How many of the [existing] partial bytes this response continues from. */
    fun keptBytes(status: Int, contentRange: String?, existing: Long): Long {
        if (existing <= 0) return 0
        return when (status) {
            HttpURLConnection.HTTP_PARTIAL -> {
                if (contentRange?.trim()?.startsWith("bytes $existing-") != true) {
                    throw ResumeRejected("Unexpected Content-Range: $contentRange")
                }
                existing
            }
            // 416: the partial file is not a prefix of what the server has.
            416 -> throw ResumeRejected("HTTP 416")
            // Any other answer carries the whole file or an error.
            else -> 0
        }
    }
}
