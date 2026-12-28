"""Tests for the jq filters behind publish-to-gitlab.sh.

The script's HTTP failures are loud and the job is safe to rerun, so these
cover only the decisions that would fail silently: what pruning deletes and
which checksum GitLab is serving.
"""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import unittest

HERE = Path(__file__).resolve().parent


def jq(filter_name: str, data: object, *args: str) -> list[str]:
    result = subprocess.run(
        ["jq", "-r", *args, "-f", str(HERE / filter_name)],
        input=json.dumps(data), text=True, capture_output=True, check=True,
    )
    return result.stdout.split()


def prune(packages: list[tuple[int, str, str]], keep: int = 3, latest: str = "") -> list[str]:
    data = [{"id": i, "name": name, "version": version} for i, name, version in packages]
    out = jq("gitlab-prune.jq", data, "--argjson", "keep", str(keep), "--arg", "latest", latest)
    return [out[i + 2] for i in range(0, len(out), 3)]


class PruneTest(unittest.TestCase):
    def test_keeps_the_newest_production_versions(self) -> None:
        self.assertEqual(prune([
            (1, "lantern", "10.0.2"), (2, "lantern", "10.0.10"),
            (3, "lantern", "10.0.5"), (4, "lantern", "9.9.9"),
        ], keep=2), ["10.0.2", "9.9.9"])

    def test_never_prunes_the_latest_release(self) -> None:
        # Newer partial releases take every slot but have no GitLab release.
        self.assertEqual(prune([
            (1, "lantern", "10.0.1"), (2, "lantern", "10.0.2"),
            (3, "lantern", "10.0.3"), (4, "lantern", "10.0.4"),
        ], latest="v10.0.1"), [])

    def test_prunes_betas_a_production_release_superseded(self) -> None:
        self.assertEqual(prune([
            (1, "lantern", "11.0.0"),
            (2, "lantern-beta", "11.0.0-beta.5"), (3, "lantern-beta", "10.0.3-beta-10"),
            (4, "lantern-beta", "11.0.1-beta.3"),
        ]), ["11.0.0-beta.5", "10.0.3-beta-10"])

    def test_keeps_betas_until_production_exists(self) -> None:
        self.assertEqual(prune([(1, "lantern-beta", "11.0.1-beta.3")]), [])


class ServedTest(unittest.TestCase):
    def served(self, files: list[dict]) -> list[str]:
        return jq("gitlab-served.jq", files)

    def test_newest_upload_of_a_name_wins(self) -> None:
        self.assertEqual(self.served([
            {"id": 1, "file_name": "a.dmg", "file_sha256": "old"},
            {"id": 2, "file_name": "a.dmg", "file_sha256": "new"},
        ]), ["a.dmg", "new"])

    def test_ignores_files_pending_deletion(self) -> None:
        self.assertEqual(self.served([
            {"id": 1, "file_name": "a.dmg", "file_sha256": "kept"},
            {"id": 2, "file_name": "a.dmg", "file_sha256": "gone", "status": "pending_destruction"},
        ]), ["a.dmg", "kept"])


if __name__ == "__main__":
    unittest.main()
