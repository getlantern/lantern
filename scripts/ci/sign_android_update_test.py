#!/usr/bin/env python3

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
from unittest import TestCase, main

SCRIPT = pathlib.Path(__file__).resolve().parent / "sign_android_update.sh"


class SignAndroidUpdateTest(TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = pathlib.Path(directory.name)
        self.properties = self.work / "sideload-update.properties"
        self.apk = self.work / "lantern-installer.apk"
        self.apk.write_bytes(b"apk bytes")
        self.signature = self.work / "out" / "lantern-installer.apk.update-signature"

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
        return self.run_script("sign", str(self.work / "out"), str(self.apk), key=key)

    def test_signs_with_any_pinned_key(self) -> None:
        first, first_public = self.keygen("first.pem")
        second, second_public = self.keygen("second.pem")
        self.properties.write_text(f"update.public-keys={first_public},{second_public}\n")
        for key in (first, second):
            result = self.sign(key)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(self.signature.read_text())
            self.assertNotIn("PRIVATE KEY", result.stdout + result.stderr)

    def test_refuses_an_unpinned_or_missing_key(self) -> None:
        key, _ = self.keygen("key.pem")
        _, other_public = self.keygen("other.pem")
        for pinned in ("", other_public):
            self.properties.write_text(f"update.public-keys={pinned}\n")
            result = self.sign(key)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("does not match a key", result.stderr)
        self.assertIn("is not set", self.sign("").stderr)
        self.assertFalse(self.signature.exists())

    def test_keygen_does_not_overwrite(self) -> None:
        key, _ = self.keygen("key.pem")
        self.assertNotEqual(self.run_script("keygen", str(self.work / "key.pem")).returncode, 0)
        self.assertEqual((self.work / "key.pem").read_text(), key)


if __name__ == "__main__":
    main()
