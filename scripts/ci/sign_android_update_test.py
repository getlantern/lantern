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
        self.properties.write_text(f"update.public-keys={first_public},{second_public}\n")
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

    def test_committed_keys_are_usable(self) -> None:
        self.properties = PROPERTIES
        result = self.run_script("check-keys")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_a_malformed_key_beside_a_working_one(self) -> None:
        key, public = self.keygen("key.pem")
        for bad in ("not-base64", base64.b64encode(b"not a key").decode(), public[:-8], f"{public[:40]}!{public[40:]}"):
            for pinned in (f"{public},{bad}", f"{bad},{public}"):
                with self.subTest(pinned=pinned):
                    self.properties.write_text(f"update.public-keys={pinned}\n")
                    result = self.sign(key)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("not a base64 P-256 public key", result.stderr)
        self.assertFalse(self.out.exists())

    def test_refuses_an_unpinned_or_missing_key(self) -> None:
        key, _ = self.keygen("key.pem")
        _, other_public = self.keygen("other.pem")
        for pinned, error in (("", "no update.public-keys"), (other_public, "does not match a key")):
            self.properties.write_text(f"update.public-keys={pinned}\n")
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
