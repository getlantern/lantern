package org.getlantern.lantern.updater

import android.content.pm.PackageManager
import android.os.Build
import java.io.File
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.PublicKey
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Locale

/** Decides whether a downloaded APK came from our release build. */
internal object SideloadUpdateTrust {
    /** Splits a comma-separated build setting, dropping blanks. */
    fun splitList(value: String): List<String> =
        value.split(',').map { it.trim() }.filter { it.isNotEmpty() }

    fun normalizeHex(value: String): String =
        value.trim().replace(":", "").replace(" ", "").lowercase(Locale.US)

    /** Flags that make getPackageArchiveInfo return an APK's certificates. */
    @Suppress("DEPRECATION")
    fun archiveCertificateFlags(sdk: Int): Int =
        if (sdk >= Build.VERSION_CODES.P) {
            // Android 9 and 10 only read an archive's certificates for GET_SIGNATURES.
            PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES
        } else {
            PackageManager.GET_SIGNATURES
        }

    /** The signer must be one of [trusted], a comma-separated list of SHA-256 digests. */
    fun requireTrustedCertificate(actual: String, trusted: String) {
        val certificates = splitList(trusted).map(::normalizeHex)
        require(certificates.isNotEmpty()) {
            "Expected sideload signing certificate is not configured"
        }
        require(normalizeHex(actual) in certificates) {
            "APK signing certificate does not match expected sideload certificate"
        }
    }

    /**
     * [signature] must be an ECDSA P-256/SHA-256 signature over the whole [apk]
     * by one of [publicKeys] (X.509 encoded).
     */
    fun requireValidSignature(apk: File, signature: ByteArray, publicKeys: List<ByteArray>) {
        require(publicKeys.isNotEmpty()) { "Update signing key is not configured" }
        val keys = KeyFactory.getInstance("EC")
        val valid = publicKeys.any { encoded ->
            verifies(apk, signature, keys.generatePublic(X509EncodedKeySpec(encoded)))
        }
        require(valid) { "APK update signature is not valid" }
    }

    private fun verifies(apk: File, signature: ByteArray, key: PublicKey): Boolean {
        val verifier = Signature.getInstance("SHA256withECDSA")
        verifier.initVerify(key)
        apk.inputStream().use { input ->
            val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                verifier.update(buffer, 0, read)
            }
        }
        // Malformed signatures throw instead of returning false.
        return try {
            verifier.verify(signature)
        } catch (_: GeneralSecurityException) {
            false
        }
    }
}
