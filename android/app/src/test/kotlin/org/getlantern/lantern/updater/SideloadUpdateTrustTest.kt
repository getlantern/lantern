package org.getlantern.lantern.updater

import android.content.pm.PackageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64

class SideloadUpdateTrustTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val current = "a".repeat(64)
    private val next = "b".repeat(64)
    private lateinit var apk: File

    @Before
    fun writeApk() {
        // Larger than one read buffer.
        apk = folder.newFile("Lantern.apk").apply { writeBytes(ByteArray(100_000) { it.toByte() }) }
    }

    private fun keyPair(): KeyPair = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1"))
        generateKeyPair()
    }

    private fun sign(pair: KeyPair): ByteArray = Signature.getInstance("SHA256withECDSA").run {
        initSign(pair.private)
        update(apk.readBytes())
        sign()
    }

    private fun assertRejected(message: String, block: () -> Unit) {
        assertEquals(message, assertThrows(IllegalArgumentException::class.java) { block() }.message)
    }

    @Suppress("DEPRECATION")
    @Test
    fun asksForCertificatesInAWayEveryAndroidVersionAnswers() {
        val both = PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES
        assertEquals(PackageManager.GET_SIGNATURES, SideloadUpdateTrust.archiveCertificateFlags(27))
        for (sdk in listOf(28, 29, 30, 37)) {
            assertEquals(both, SideloadUpdateTrust.archiveCertificateFlags(sdk))
        }
    }

    @Test
    fun acceptsEveryListedCertificate() {
        val trusted = "$current, ${next.uppercase().chunked(2).joinToString(":")}"
        SideloadUpdateTrust.requireTrustedCertificate(current, trusted)
        SideloadUpdateTrust.requireTrustedCertificate(next, trusted)
    }

    @Test
    fun rejectsOtherAndUnconfiguredCertificates() {
        assertRejected("APK signing certificate does not match expected sideload certificate") {
            SideloadUpdateTrust.requireTrustedCertificate("c".repeat(64), "$current,$next")
        }
        assertRejected("Expected sideload signing certificate is not configured") {
            SideloadUpdateTrust.requireTrustedCertificate(current, " , ")
        }
    }

    @Test
    fun acceptsASignatureByAnyListedKey() {
        val first = keyPair()
        val second = keyPair()
        val keys = listOf(first.public.encoded, second.public.encoded)
        SideloadUpdateTrust.requireValidSignature(apk, sign(first), keys)
        SideloadUpdateTrust.requireValidSignature(apk, sign(second), keys)
    }

    @Test
    fun rejectsAnotherKeyAChangedApkAndGarbage() {
        val pair = keyPair()
        val keys = listOf(pair.public.encoded)
        val signature = sign(pair)
        val message = "APK update signature is not valid"
        assertRejected(message) {
            SideloadUpdateTrust.requireValidSignature(apk, sign(keyPair()), keys)
        }
        assertRejected(message) {
            SideloadUpdateTrust.requireValidSignature(apk, ByteArray(0), keys)
        }
        assertRejected(message) {
            SideloadUpdateTrust.requireValidSignature(apk, byteArrayOf(1, 2, 3), keys)
        }
        apk.appendBytes(byteArrayOf(0))
        assertRejected(message) {
            SideloadUpdateTrust.requireValidSignature(apk, signature, keys)
        }
    }

    @Test
    fun rejectsEverythingWithoutAConfiguredKey() {
        assertRejected("Update signing key is not configured") {
            SideloadUpdateTrust.requireValidSignature(apk, sign(keyPair()), emptyList())
        }
    }

    /** Made with scripts/ci/sign_android_update.sh, so CI and the app agree on the format. */
    @Test
    fun acceptsASignatureFromTheCiScript() {
        val fixture = folder.newFile("fixture.apk").apply { writeText("fixture apk") }
        SideloadUpdateTrust.requireValidSignature(
            fixture,
            Base64.getDecoder().decode("MEYCIQDCDNlGzxszwfiqwHT4/VYWficETOZOE5blG98AgkpF2QIhANx+EH9+6PAmM5VE5Bt3Ppc8R992VgvOACzdSJk0nfcT"),
            SideloadUpdateTrust.splitList("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7IT8p4DfFU78WpOmKxMU49Wq6F77n3OlEPqUHv/Pwz9btw2tAsZ97fg/zIgxh51+k9v91SC/YqROJ8yKSZCzDQ==").map { Base64.getDecoder().decode(it) },
        )
    }
}
