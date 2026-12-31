#!/usr/bin/env python3

from __future__ import annotations

import base64
import os
import pathlib
import subprocess
import tempfile
from unittest import TestCase, main

CI = pathlib.Path(__file__).resolve().parent
SCRIPT = CI / "sign_android_update.sh"
PROPERTIES = CI.parents[1] / "android" / "sideload-update.properties"


class SignAndroidUpdateTest(TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = pathlib.Path(directory.name)
        self.properties = self.work / "sideload-update.properties"
        self.apks = [self.work / "lantern-installer.apk", self.work / "lantern-installer-armv7.apk"]
        for apk in self.apks:
            apk.write_bytes(apk.name.encode())
        self.out = self.work / "out"

    def run_script(self, *args: str, key: str = "") -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            env={
                "PATH": os.environ["PATH"],
                "ANDROID_UPDATE_SIGNING_KEY": key,
                "SIDELOAD_UPDATE_PROPERTIES": str(self.properties),
            },
            capture_output=True,
            text=True,
        )

    def pin(self, keys: str) -> None:
        self.properties.write_text(f"# comment\nsigning.certificates={'a' * 64}\n\nupdate.public-keys={keys}\n")

    def verify(self) -> subprocess.CompletedProcess:
        return self.run_script("verify", str(self.out), *map(str, self.apks))

    def keygen(self, name: str) -> tuple[str, str]:
        path = self.work / name
        result = self.run_script("keygen", str(path))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        return path.read_text(), result.stdout.strip().rsplit(" ", 1)[1]

    def sign(self, key: str) -> subprocess.CompletedProcess:
        return self.run_script("sign", str(self.out), *map(str, self.apks), key=key)

    def test_signs_with_any_pinned_key(self) -> None:
        first, first_public = self.keygen("first.pem")
        second, second_public = self.keygen("second.pem")
        self.pin(f"{first_public},{second_public}")
        for key, public in ((first, first_public), (second, second_public)):
            result = self.sign(key)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("PRIVATE KEY", result.stdout + result.stderr)
            (self.work / "public.der").write_bytes(base64.b64decode(public))
            for apk in self.apks:
                signature = (self.out / f"{apk.name}.update-signature").read_text()
                (self.work / "signature").write_bytes(base64.b64decode(signature, validate=True))
                subprocess.run(
                    ["openssl", "dgst", "-sha256", "-keyform", "DER",
                     "-verify", str(self.work / "public.der"),
                     "-signature", str(self.work / "signature"), str(apk)],
                    check=True, capture_output=True,
                )

    def test_verify_rejects_swapped_changed_and_unpinned_signatures(self) -> None:
        key, public = self.keygen("key.pem")
        _, other_public = self.keygen("other.pem")
        self.pin(f"{other_public},{public}")
        self.assertEqual(self.sign(key).returncode, 0)
        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotEqual(self.run_script("verify", str(self.out)).returncode, 0)

        self.pin(other_public)
        self.assertIn("does not match lantern-installer.apk", self.verify().stderr)
        self.pin(public)
        first, second = (self.out / f"{apk.name}.update-signature" for apk in self.apks)
        original = first.read_text()
        for bad in (second.read_text(), base64.b64encode(b"\x30\x06" + b"s" * 6).decode(), ""):
            first.write_text(bad)
            self.assertNotEqual(self.verify().returncode, 0)
        first.unlink()
        self.assertNotEqual(self.verify().returncode, 0)
        first.write_text(original)
        self.apks[1].write_bytes(b"changed")
        self.assertIn("does not match lantern-installer-armv7.apk", self.verify().stderr)

    def test_refuses_settings_gradle_would_read_differently(self) -> None:
        _, public = self.keygen("key.pem")
        self.pin(public)
        self.assertEqual(self.run_script("check-keys").returncode, 0)
        good = self.properties.read_text()
        for extra in ("update.public-keys=\n", " update.public-keys=\n", "update.public-keys : x\n",
                      f"signing.certificates={'b' * 64}\n", "update.public\\-keys=\n"):
            with self.subTest(extra=extra):
                self.properties.write_text(good + extra)
                self.assertNotEqual(self.run_script("check-keys").returncode, 0)
        for stray in ("\r", "\\", " ", "\t", "!", "\u00e9"):
            for value in (public, "a" * 64):
                with self.subTest(stray=stray, value=value):
                    broken = good.replace(value, f"{value[:40]}{stray}{value[40:]}")
                    self.properties.write_bytes(broken.encode())
                    self.assertNotEqual(self.run_script("check-keys").returncode, 0)
        for certificates in ("", "a" * 63, "a" * 65, f"{'a' * 64},", f"{'a' * 64},b"):
            with self.subTest(certificates=certificates):
                self.properties.write_text(good.replace("a" * 64, certificates))
                self.assertNotEqual(self.run_script("check-keys").returncode, 0)
        self.properties.write_text(good.replace("a" * 64, f"{'a' * 64},{'b' * 64}"))
        self.assertEqual(self.run_script("check-keys").returncode, 0)
        self.properties.write_text(good.replace("\n\n", "\n"))
        self.assertEqual(self.run_script("check-keys").returncode, 0)

    def test_committed_keys_are_usable(self) -> None:
        self.properties = PROPERTIES
        result = self.run_script("check-keys")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_a_malformed_key_beside_a_working_one(self) -> None:
        key, public = self.keygen("key.pem")
        for bad in ("bm90", base64.b64encode(b"not a key").decode(), public[:-8]):
            for pinned in (f"{public},{bad}", f"{bad},{public}"):
                with self.subTest(pinned=pinned):
                    self.pin(pinned)
                    result = self.sign(key)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("not a base64 P-256 public key", result.stderr)
        self.assertFalse(self.out.exists())

    def test_refuses_an_unpinned_or_missing_key(self) -> None:
        key, _ = self.keygen("key.pem")
        _, other_public = self.keygen("other.pem")
        for pinned, error in (("", "unexpected characters"), (other_public, "does not match a key")):
            self.pin(pinned)
            result = self.sign(key)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        self.assertIn("is not set", self.sign("").stderr)
        self.assertFalse(self.out.exists())

    def test_apks_must_carry_the_first_listed_certificate(self) -> None:
        current, following, other = "a" * 64, "b" * 64, "c" * 64
        stub = self.work / "bin" / "apksigner"
        stub.parent.mkdir()
        stub.write_text('#!/bin/sh\necho "Signer #1 certificate SHA-256 digest: $SIGNER"\n')
        stub.chmod(0o755)
        for listed, signer, passes in (
            (current, current, True),
            (f"{current},{following}", current, True),
            (f"{current},{following}", following, False),
            (f"{current},{following}", other, False),
            (f"{current},typo", current, False),
        ):
            with self.subTest(listed=listed, signer=signer):
                self.properties.write_text(f"signing.certificates={listed}\n")
                result = subprocess.run(
                    ["bash", str(CI / "verify_android_signing.sh"), "apk", str(self.apks[0])],
                    env={
                        "PATH": f"{stub.parent}:{os.environ['PATH']}",
                        "SIDELOAD_UPDATE_PROPERTIES": str(self.properties),
                        "SIGNER": signer,
                    },
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)

    def apksigner_stub(self) -> pathlib.Path:
        # Prints $LEGACY for the Android 8.1 view, $SIGNER from Android 9 and $BUILT
        # (default $LEGACY) for an APK as built; records "sign" calls.
        stub = self.work / "bin" / "apksigner"
        stub.parent.mkdir()
        stub.write_text(
            '#!/bin/sh\n'
            'if [ "$1" = sign ]; then echo "$*" >>"$CALLS"; exit 0; fi\n'
            'case "$*" in\n'
            '*--max-sdk-version*) signer="$LEGACY" ;;\n'
            '*--min-sdk-version*) signer="$SIGNER" ;;\n'
            '*) signer="${BUILT:-$LEGACY}" ;;\n'
            'esac\n'
            'echo "Signer #1 certificate DN: ${DN:-CN=Lantern}"\n'
            'echo "Signer #1 certificate SHA-256 digest: $signer"\n'
        )
        stub.chmod(0o755)
        return stub

    def test_rotated_apks_hand_over_to_the_second_listed_certificate(self) -> None:
        current, following, other = "a" * 64, "b" * 64, "c" * 64
        stub = self.apksigner_stub()
        for listed, legacy, signer, passes in (
            (f"{current},{following}", current, following, True),
            (f"{current},{following}", current, current, False),
            (f"{current},{following}", following, following, False),
            (f"{current},{following}", current, other, False),
            (current, current, current, False),
        ):
            with self.subTest(listed=listed, legacy=legacy, signer=signer):
                self.properties.write_text(f"signing.certificates={listed}\n")
                result = subprocess.run(
                    ["bash", str(CI / "verify_android_signing.sh"), "rotated-apk", str(self.apks[0])],
                    env={
                        "PATH": f"{stub.parent}:{os.environ['PATH']}",
                        "SIDELOAD_UPDATE_PROPERTIES": str(self.properties),
                        "LEGACY": legacy, "SIGNER": signer,
                    },
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)

    def test_a_certificate_name_is_not_read_as_its_digest(self) -> None:
        current, other = "a" * 64, "b" * 64
        stub = self.apksigner_stub()
        self.properties.write_text(f"signing.certificates={current}\n")
        result = subprocess.run(
            ["bash", str(CI / "verify_android_signing.sh"), "apk", str(self.apks[0])],
            env={
                "PATH": f"{stub.parent}:{os.environ['PATH']}",
                "SIDELOAD_UPDATE_PROPERTIES": str(self.properties),
                "DN": f"CN=x certificate SHA-256 digest: {current}", "LEGACY": other,
            },
            capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"is signed by {other}", result.stderr)

    def test_rotation_signs_every_apk_with_both_keys_from_android_9(self) -> None:
        current, following = "a" * 64, "b" * 64
        stub = self.apksigner_stub()
        self.properties.write_text(f"signing.certificates={current},{following}\n")
        lineage = self.work / "signing.lineage"
        lineage.write_bytes(b"lineage")
        calls = self.work / "calls"
        keystore = base64.b64encode(b"keystore").decode()
        env = {
            "PATH": f"{stub.parent}:{os.environ['PATH']}",
            "SIDELOAD_UPDATE_PROPERTIES": str(self.properties),
            "CALLS": str(calls), "LEGACY": current, "SIGNER": following,
            "KEYSTORE": keystore,
            "GRADLE_PROPERTIES": "KEYSTORE_PWD=one\r\nKEY_ALIAS = current key\nKEY_PWD=two\n",
            "ANDROID_NEXT_KEYSTORE": keystore, "ANDROID_NEXT_KEYSTORE_PWD": "three",
            "ANDROID_NEXT_KEY_ALIAS": "next key", "ANDROID_NEXT_KEY_PWD": "four",
        }

        def rotate(overrides: dict[str, str], path: pathlib.Path = lineage) -> subprocess.CompletedProcess:
            calls.write_text("")
            return subprocess.run(
                ["bash", str(CI / "rotate_android_signing.sh"), str(path), *map(str, self.apks)],
                env={**env, **overrides}, capture_output=True, text=True,
            )

        result = rotate({})
        self.assertEqual(result.returncode, 0, result.stderr)
        signed = calls.read_text().splitlines()
        self.assertEqual(len(signed), len(self.apks))
        for call, apk in zip(signed, self.apks):
            self.assertIn("--ks-key-alias current key ", call)
            self.assertIn("--next-signer ", call)
            self.assertIn("--ks-key-alias next key ", call)
            self.assertIn(f"--lineage {lineage} --rotation-min-sdk-version 28 ", call)
            self.assertTrue(call.endswith(str(apk)), call)
            # Passwords reach apksigner through the environment, not the command line.
            for password in ("one", "two", "three", "four"):
                self.assertNotIn(f" {password} ", f"{call} ")

        for overrides, path, error in (
            ({}, self.work / "missing.lineage", "missing signing lineage"),
            ({"GRADLE_PROPERTIES": "KEY_ALIAS=current key\n"}, lineage, "GRADLE_PROPERTIES must set"),
            ({"ANDROID_NEXT_KEYSTORE": ""}, lineage, "ANDROID_NEXT_KEYSTORE"),
            ({"SIGNER": current}, lineage, "is signed by"),
        ):
            with self.subTest(error=error):
                result = rotate(overrides, path)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)

        # An APK the build didn't sign with the current key is never signed.
        result = rotate({"BUILT": "c" * 64})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is signed by", result.stderr)
        self.assertEqual(calls.read_text(), "")

    def test_the_app_reads_the_published_metadata_field(self) -> None:
        installer = next((CI.parents[1] / "android/app/src/main").rglob("AndroidSideloadInstaller.kt")).read_text()
        self.assertIn('getString("android_update_signature")', installer)
        self.assertIn('METADATA_SUFFIX = ".update.json"', installer)
        self.assertIn("SideloadUpdateTrust.requireValidSignature(", installer)
        self.assertIn("SideloadUpdateTrust.requireTrustedCertificate(", installer)

    def test_keygen_does_not_overwrite(self) -> None:
        key, _ = self.keygen("key.pem")
        self.assertNotEqual(self.run_script("keygen", str(self.work / "key.pem")).returncode, 0)
        self.assertEqual((self.work / "key.pem").read_text(), key)


if __name__ == "__main__":
    main()
