from __future__ import annotations

import base64
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]


def evaluate_condition(condition: str, values: dict[str, str], cancelled: bool = False) -> bool:
    condition = re.sub(r"needs\.([\w.-]+)", lambda match: repr(values[match[1]]), condition)
    condition = condition.replace("always()", "True").replace("cancelled()", str(cancelled))
    condition = re.sub(r"!(?!=)", " not ", condition).replace("&&", " and ").replace("||", " or ")
    scope = {"contains": lambda text, part: part in text}
    return eval(" ".join(condition.split()), {"__builtins__": {}}, scope)


class ReleaseWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.bin = self.work / "bin"
        self.bin.mkdir()
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "COMMAND_LOG": str(self.work / "commands.jsonl"),
            "GITHUB_OUTPUT": str(self.work / "output"),
            "BUILD_TYPE": "production", "PLATFORM": "all", "LINUX_ARCH": "all",
            "INSTALLER_BASE_NAME": "lantern-installer",
            "RELEASE_TAG": "v9.2.0", "VERSION": "9.2.0", "STORAGE_VERSION": "9.2.0",
            "BUCKET": "release-test", "GITHUB_REPOSITORY": "getlantern/lantern",
            "GITHUB_SHA": "a" * 40,
        }
        # Only the workflow's shell runs; external commands record their arguments.
        for name in ("gh", "aws", "python3"):
            command = self.bin / name
            command.write_text(f"#!{sys.executable}\n" + '''
import json, os, subprocess, sys
from pathlib import Path
name = Path(sys.argv[0]).name
with open(os.environ["COMMAND_LOG"], "a") as log:
    log.write(json.dumps([name, *sys.argv[1:]]) + "\\n")
if name == os.environ.get("FAIL_COMMAND"):
    sys.exit(1)
if name == "gh" and sys.argv[1:3] == ["release", "view"]:
    if os.environ.get("RELEASE_VIEW_ERROR"):
        print(os.environ["RELEASE_VIEW_ERROR"], file=sys.stderr)
        sys.exit(1)
    print(os.environ.get("IS_DRAFT", "true"))
if name == "python3" and sys.argv[1].endswith("generate_update_metadata.py"):
    sys.exit(subprocess.call([sys.executable, *sys.argv[1:]]))
if name == "aws" and sys.argv[1:3] == ["s3api", "head-object"]:
    checksum = os.environ.get("EXISTING_NIGHTLY_SHA256")
    if checksum:
        print(checksum)
    else:
        print("An error occurred (" + os.environ.get("NIGHTLY_HEAD_ERROR", "404") + ")", file=sys.stderr)
        sys.exit(1)
if name == "aws" and sys.argv[1:3] == ["s3", "cp"] and sys.argv[3].endswith(".update.json"):
    if not sys.argv[4].startswith("s3://"):
        previous = os.environ.get("PREVIOUS_NIGHTLY_BUILD")
        if previous:
            Path(sys.argv[4]).write_text(json.dumps({"sparkle_version": previous}))
        else:
            print("An error occurred (" + os.environ.get("NIGHTLY_FETCH_ERROR", "404") + ")", file=sys.stderr)
            sys.exit(1)
    else:
        Path(os.environ["COMMAND_LOG"]).with_suffix(".metadata").write_text(Path(sys.argv[3]).read_text())
''')
            command.chmod(0o755)

    def commands(self) -> list[list[str]]:
        log = self.work / "commands.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def run_step(self, name: str, job: str = "release-finalize", **env: str) -> subprocess.CompletedProcess:
        step = next(step for step in self.jobs[job]["steps"] if step["name"] == name)
        return subprocess.run(
            ["bash", "-e", "-o", "pipefail", "-c", step["run"]],
            cwd=self.work, env={**self.env, **env}, text=True, capture_output=True, timeout=10,
        )

    def run_s3_upload(self, build_type: str, platforms: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(ROOT / "scripts/ci/publish-to-s3.sh"),
             build_type, "9.2.0", "lantern-installer", platforms],
            cwd=self.work, env={**self.env, **env}, text=True, capture_output=True, timeout=10,
        )

    def resolve_test_run_setting(self, job: str, value: str, step_name: str | None = None) -> str:
        environment = dict(self.jobs[job].get("env", {}))
        if step_name:
            step = next(step for step in self.jobs[job]["steps"] if step["name"] == step_name)
            environment.update(step.get("env", {}))
        return re.sub(
            r"\$\{\{\s*needs\.set-metadata\.outputs\.is_test_run\s*\}\}", value,
            environment.get("IS_TEST_RUN", "false"),
        )

    def modern_bash(self) -> str:
        # The Linux runner uses Bash 4+; macOS's system Bash lacks associative arrays.
        for candidate in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash"):
            if candidate and Path(candidate).is_file():
                version = subprocess.run(
                    [candidate, "-c", "test ${BASH_VERSINFO[0]} -ge 4"],
                    capture_output=True, timeout=10,
                )
                if version.returncode == 0:
                    return candidate
        raise unittest.SkipTest("this step requires Bash 4 or newer")

    def run_metadata(self, tag: str, existing_tags: tuple[str, ...] = ()) -> tuple[subprocess.CompletedProcess, dict[str, str]]:
        shell = self.modern_bash()
        step = next(step for step in self.jobs["set-metadata"]["steps"] if step.get("id") == "meta")
        expressions = {
            "github.event_name": "push",
            "github.event.inputs.build_type": "",
            "github.event.inputs.platforms": "",
            "github.event.inputs.linux_arch": "",
            "github.event.inputs.publish_mobile_stores": "",
            "github.event.repository.default_branch": "main",
            "github.ref_name": tag,
        }
        script = re.sub(r"\$\{\{\s*(.*?)\s*\}\}", lambda match: expressions[match[1].strip()], step["run"])
        with tempfile.TemporaryDirectory(dir=self.work) as temporary:
            repo = Path(temporary)
            output = repo / "output"
            env = {
                **{key: value for key, value in self.env.items() if not key.startswith("GIT_")},
                "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                "GITHUB_REF": f"refs/tags/{tag}", "GITHUB_RUN_NUMBER": "123",
                "GITHUB_OUTPUT": str(output),
            }
            for args in (
                ["init", "--quiet"],
                ["-c", "user.name=Release test", "-c", "user.email=release@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "Release fixture"],
                *(["tag", value] for value in dict.fromkeys((*existing_tags, tag))),
            ):
                subprocess.run(
                    ["git", *args], cwd=repo, env=env, check=True,
                    text=True, capture_output=True, timeout=10,
                )
            (repo / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            result = subprocess.run(
                [shell, "-e", "-o", "pipefail", "-c", script],
                cwd=repo, env=env, text=True, capture_output=True, timeout=10,
            )
            outputs = dict(line.split("=", 1) for line in output.read_text().splitlines()) if output.exists() else {}
            return result, outputs

    def test_numbered_beta_metadata_preserves_version_and_platform_storage(self) -> None:
        for platform in ("all", "windows", "macos", "linux", "android", "ios"):
            with self.subTest(platform=platform):
                suffix = "" if platform == "all" else f"-{platform}"
                tag = f"v10.0.4-beta.10{suffix}"
                result, outputs = self.run_metadata(
                    tag, ("v10.0.3", "v10.0.3-beta-10", "v10.0.4-beta.9"),
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(outputs["build_type"], "beta")
                self.assertEqual(outputs["release_tag"], tag)
                self.assertEqual(outputs["version"], "10.0.4-beta.10")
                self.assertEqual(outputs["storage_version"], tag[1:])
                self.assertEqual(outputs["platform"], platform)
                self.assertEqual(outputs["linux_arch"], "all" if platform in ("all", "linux") else "amd64")

    def test_stable_metadata_promotes_the_same_base_beta(self) -> None:
        for platform in ("all", "android"):
            with self.subTest(platform=platform):
                suffix = "" if platform == "all" else f"-{platform}"
                tag = f"v10.0.4{suffix}"
                result, outputs = self.run_metadata(tag, ("v10.0.4-beta.10",))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(outputs["build_type"], "production")
                self.assertEqual(outputs["version"], "10.0.4")
                self.assertEqual(outputs["storage_version"], tag[1:])
                self.assertEqual(outputs["platform"], platform)

    def test_legacy_and_malformed_beta_tags_fail_before_metadata_output(self) -> None:
        for tag in (
            "v10.0.4-beta", "v10.0.4-beta-10", "v10.0.4-beta10",
            "v10.0.4-beta.01", "v10.0.4-beta.ten", "v10.0.4-beta.10-plan9",
        ):
            with self.subTest(tag=tag):
                result, outputs = self.run_metadata(tag, ("v10.0.3",))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("not a valid release version", result.stderr)
                self.assertEqual(outputs, {})

    def test_same_base_beta_migration_fails_before_metadata_output(self) -> None:
        for existing in ("v10.0.3-beta-10", "v10.0.3"):
            with self.subTest(existing=existing):
                result, outputs = self.run_metadata("v10.0.3-beta.11", (existing,))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("needs a higher base", result.stderr)
                self.assertEqual(outputs, {})

    def test_backwards_beta_tag_fails_before_metadata_output(self) -> None:
        result, outputs = self.run_metadata("v10.0.4-beta.9", ("v10.0.4-beta.10",))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("would go backwards", result.stderr)
        self.assertEqual(outputs, {})

    def test_only_full_production_release_becomes_latest(self) -> None:
        for build_type, platform, latest in (
            ("production", "all", "true"), ("production", "ios", "false"),
            ("production", "macos", "false"), ("beta", "all", "false"),
        ):
            with self.subTest(build_type=build_type, platform=platform):
                result = self.run_step("Publish release on success", BUILD_TYPE=build_type, PLATFORM=platform)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"--latest={latest}", self.commands()[-1])
                self.assertIn("--draft=false", self.commands()[-1])

    def test_failed_publication_does_not_report_success(self) -> None:
        result = self.run_step("Publish release on success", FAIL_COMMAND="gh")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.work / "output").exists())

    def test_cleanup_preserves_published_release_after_api_error(self) -> None:
        result = self.run_step("Clean up draft release", IS_DRAFT="false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.commands()), 1)
        self.assertEqual(self.commands()[0][1:3], ["release", "view"])

    def test_cleanup_can_delete_an_unpublished_draft(self) -> None:
        result = self.run_step("Clean up draft release")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.commands()[-1], ["gh", "release", "delete", "v9.2.0", "--yes"])

    def test_cleanup_stops_when_release_state_cannot_be_read(self) -> None:
        result = self.run_step("Clean up draft release", FAIL_COMMAND="gh")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.commands()), 1)
        self.assertEqual(self.commands()[0][1:3], ["release", "view"])

    def test_cleanup_passes_when_draft_is_already_gone(self) -> None:
        result = self.run_step("Clean up draft release", RELEASE_VIEW_ERROR="release not found")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already gone", result.stdout)
        self.assertEqual(len(self.commands()), 1)

    def test_cleanup_fails_on_other_release_view_errors(self) -> None:
        result = self.run_step("Clean up draft release", RELEASE_VIEW_ERROR="HTTP 502: Bad Gateway")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HTTP 502", result.stdout)
        self.assertEqual(len(self.commands()), 1)

    def test_testflight_step_retries_through_the_upload_script(self) -> None:
        step = next(s for s in self.jobs["upload-testflight"]["steps"] if s["name"] == "Upload to TestFlight")
        self.assertEqual(step["env"]["APPSTORE_API_KEY_ID"], "${{ secrets.APPSTORE_API_KEY_ID }}")
        self.assertEqual(step["env"]["APPSTORE_ISSUER_ID"], "${{ secrets.APPSTORE_ISSUER_ID }}")
        self.assertEqual(step["env"]["APPSTORE_API_PRIVATE_KEY"], "${{ secrets.APPSTORE_API_PRIVATE_KEY }}")
        self.assertEqual(step["env"]["IPA"], "${{ steps.filename.outputs.ipa }}")
        self.assertEqual(step["env"]["BUILD_NUMBER"], "${{ github.run_number }}")
        script = self.work / "src/scripts/ci/upload-testflight.sh"
        script.parent.mkdir(parents=True)
        shutil.copy(ROOT / "scripts/ci/upload-testflight.sh", script)
        (self.bin / "sleep").write_text("#!/usr/bin/env bash\n")
        (self.bin / "xcrun").write_text(
            "#!/usr/bin/env bash\n"
            'echo "$*" >> "$COMMAND_LOG.xcrun"\n'
            '[ -f "$COMMAND_LOG.timedout" ] && exit 0\n'
            'touch "$COMMAND_LOG.timedout"; echo "NSURLErrorDomain Code=-1001"; exit 1\n'
        )
        for name in ("sleep", "xcrun"):
            (self.bin / name).chmod(0o755)
        home = self.work / "home"
        home.mkdir()
        result = self.run_step(
            "Upload to TestFlight", job="upload-testflight", HOME=str(home), IPA="lantern-installer-nightly.ipa",
            APPSTORE_API_KEY_ID="KEYID", APPSTORE_ISSUER_ID="issuer", APPSTORE_API_PRIVATE_KEY="key",
            BUILD_NUMBER="1234",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.work / "commands.jsonl.xcrun").read_text().splitlines()
        self.assertEqual(len(calls), 2)
        self.assertIn("--file lantern-installer-nightly.ipa", calls[0])
        self.assertIn("--apiKey KEYID --apiIssuer issuer", calls[0])

    def test_alias_copy_failure_stops_verification(self) -> None:
        result = self.run_step("Promote and verify download aliases", FAIL_COMMAND="aws")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::Failed to promote download aliases", result.stdout)
        self.assertIn("s3://release-test/releases/production/9.2.0/", result.stdout)
        self.assertEqual([command[0] for command in self.commands()], ["aws"])

    def test_alias_verification_failure_reports_an_error(self) -> None:
        result = self.run_step("Promote and verify download aliases", FAIL_COMMAND="python3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::Release alignment verification failed for v9.2.0", result.stdout)
        self.assertEqual([command[0] for command in self.commands()], ["aws", "python3"])

    def test_unpublished_release_reports_an_error(self) -> None:
        result = self.run_step("Report unpublished release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::Release publication failed", result.stdout)

    def test_alias_promotion_preserves_metadata_and_verifies_public_release(self) -> None:
        result = self.run_step("Promote and verify download aliases")
        self.assertEqual(result.returncode, 0, result.stderr)
        copy, verify = self.commands()
        self.assertIn("s3://release-test/releases/production/9.2.0/", copy)
        self.assertIn("s3://release-test/releases/production/latest/", copy)
        self.assertEqual(copy[-2:], ["--copy-props", "metadata-directive"])
        self.assertIn("--no-expect-draft", verify)

    def test_upload_stages_releases_but_promotes_nightlies(self) -> None:
        directory = self.work / "lantern-installer-apk"
        directory.mkdir()
        for build_type in ("production", "beta", "nightly"):
            with self.subTest(build_type=build_type):
                suffix = "" if build_type == "production" else f"-{build_type}"
                for abi_suffix in ("", "-armv7"):
                    (directory / f"lantern-installer{suffix}{abi_suffix}.apk").write_bytes(b"installer")
                (self.work / "commands.jsonl").write_text("")
                result = self.run_s3_upload(build_type, "android")
                self.assertEqual(result.returncode, 0, result.stderr)
                destinations = [command[4] for command in self.commands()]
                # Both APKs, plus their nightly "latest" aliases.
                self.assertEqual(len(destinations), 4 if build_type == "nightly" else 2)
                self.assertIn(f"/{build_type}/9.2.0/", destinations[0])
                self.assertTrue(any(d.endswith(f"/lantern-installer{suffix}-armv7.apk") for d in destinations))
                checksum = hashlib.sha256(b"installer").hexdigest()
                for command in self.commands():
                    self.assertEqual(command[-2:], ["--metadata", f"sha256={checksum}"])

    def test_branch_nightly_uploads_without_replacing_shared_aliases(self) -> None:
        directory = self.work / "lantern-installer-apk"
        directory.mkdir()
        filenames = ("lantern-installer-nightly.apk", "lantern-installer-nightly-armv7.apk")
        for filename in filenames:
            (directory / filename).write_bytes(b"branch installer")

        result = self.run_s3_upload(
            "nightly", "android", IS_TEST_RUN=self.resolve_test_run_setting("upload-s3", "true"),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            [command[4] for command in self.commands()],
            [f"s3://release-test/releases/nightly/9.2.0/{filename}" for filename in filenames],
        )
        self.assertNotIn("https://s3.amazonaws.com/release-test/releases/nightly/latest/", result.stdout)

    def test_nightly_feed_only_promotes_new_signed_main_builds(self) -> None:
        filename = "lantern-installer-nightly.exe"
        artifact = self.work / "lantern-installer-exe" / filename
        artifact.parent.mkdir()
        artifact.write_bytes(b"signed installer")
        signature = self.work / "lantern-installer-exe-signature" / f"{filename}.sparkle-signature"
        signature.parent.mkdir()
        cases = (
            ("new signed main", True, "false", "", "404", True, True),
            ("newer than previous", True, "false", "885", "404", True, True),
            ("older rerun", True, "false", "895", "404", True, False),
            ("same build", True, "false", "886", "404", True, False),
            ("branch build", True, "true", "", "404", True, False),
            ("unsigned main", False, "false", "", "404", True, False),
            ("storage failure", True, "false", "", "AccessDenied", False, False),
        )
        for label, signed, is_test_run, previous, fetch_error, success, promote in cases:
            with self.subTest(label=label):
                if signed:
                    signature.write_text(base64.b64encode(b"s" * 64).decode())
                else:
                    signature.unlink(missing_ok=True)
                (self.work / "commands.jsonl").write_text("")
                result = self.run_s3_upload(
                    "nightly", "windows", IS_TEST_RUN=is_test_run, SPARKLE_VERSION="886",
                    PREVIOUS_NIGHTLY_BUILD=previous, NIGHTLY_FETCH_ERROR=fetch_error,
                )
                self.assertEqual(result.returncode == 0, success, result.stderr)
                versioned = f"s3://release-test/releases/nightly/9.2.0/{filename}"
                latest = f"s3://release-test/releases/nightly/latest/{filename}"
                if promote:
                    # Installer alias waits for the feed check.
                    expected = [versioned, f"{versioned}.update.json", latest, f"{latest}.update.json"]
                else:
                    expected = [versioned]
                published = [c[4] for c in self.commands() if c[:3] == ["aws", "s3", "cp"]
                             and c[4].startswith("s3://")]
                self.assertEqual(published, expected)
                if promote:
                    metadata = json.loads((self.work / "commands.metadata").read_text())
                    self.assertEqual(metadata["channel"], "nightly")
                    self.assertEqual(metadata["sparkle_version"], "886")
                    self.assertEqual(metadata["url"], f"https://s3.amazonaws.com/release-test/releases/nightly/9.2.0/{filename}")

    def test_nightly_reruns_preserve_versioned_desktop_installer_bytes(self) -> None:
        checksum = hashlib.sha256(b"installer").hexdigest()
        for platform, extension in (("windows", "exe"), ("macos", "dmg")):
            artifact = self.work / f"lantern-installer-{extension}" / f"lantern-installer-nightly.{extension}"
            artifact.parent.mkdir()
            artifact.write_bytes(b"installer")
            # Branch builds share the versioned key, so they get the same check.
            for is_test_run, (previous, error, success) in itertools.product(("false", "true"), (
                (checksum, "404", True),
                ("a" * 64, "404", False),
                ("", "AccessDenied", False),
            )):
                with self.subTest(platform=platform, is_test_run=is_test_run, previous=previous, error=error):
                    (self.work / "commands.jsonl").write_text("")
                    result = self.run_s3_upload(
                        "nightly", platform, IS_TEST_RUN=is_test_run,
                        EXISTING_NIGHTLY_SHA256=previous, NIGHTLY_HEAD_ERROR=error,
                    )
                    self.assertEqual(result.returncode == 0, success, result.stderr)
                    uploads = [c for c in self.commands() if c[:3] == ["aws", "s3", "cp"]]
                    expected = []
                    if success:
                        # Without a signed update, latest/ keeps the previous signed installer.
                        expected.append(f"s3://release-test/releases/nightly/9.2.0/{artifact.name}")
                    self.assertEqual([c[4] for c in uploads], expected)

    def test_nightly_download_messages_point_to_the_published_artifacts(self) -> None:
        filenames = [
            "lantern-installer-nightly.dmg", "lantern-installer-nightly.exe",
            "lantern-installer-nightly.apk", "lantern-installer-nightly-armv7.apk",
            *[f"lantern-installer-nightly{suffix}.{extension}"
              for suffix in ("", "-arm64") for extension in ("deb", "rpm", "pkg.tar.zst")],
        ]
        for is_test_run in ("false", "true"):
            for message_format in ("slack", "release-notes"):
                with self.subTest(is_test_run=is_test_run, message_format=message_format):
                    if message_format == "slack":
                        setting = self.resolve_test_run_setting("release-success-notify", is_test_run, "Format Slack message")
                    else:
                        setting = self.resolve_test_run_setting("upload-release-artifacts", is_test_run)
                    result = subprocess.run(
                        ["bash", str(ROOT / "scripts/ci/format.sh"), message_format],
                        cwd=self.work,
                        env={
                            **self.env, "BUILD_TYPE": "nightly", "IS_TEST_RUN": setting,
                            "PLATFORM": "macos,windows,android,linux",
                            "GITHUB_REF_NAME": "feature/test" if is_test_run == "true" else "main",
                            "WORKFLOW_URL": "https://github.com/getlantern/lantern/actions/runs/123",
                        },
                        text=True, capture_output=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for filename in filenames:
                        versioned = f"https://s3.amazonaws.com/release-test/releases/nightly/9.2.0/{filename}"
                        latest = f"https://s3.amazonaws.com/release-test/releases/nightly/latest/{filename}"
                        self.assertIn(versioned, result.stdout)
                        self.assertEqual(result.stdout.count(latest), 0 if is_test_run == "true" else 1)

    def test_candidate_gate_requires_android_update_signatures(self) -> None:
        self.assertIn("sign-android-updates", self.jobs["nightly-gate"]["needs"])
        script = self.jobs["nightly-gate"]["steps"][0]["run"]
        results = ("METADATA", "PREFLIGHT", "MACOS", "WINDOWS", "LINUX", "ANDROID", "IOS")
        for build_type, platforms, signing, passes in (
            ("production", "all", "success", True),
            ("production", "all", "failure", False),
            ("beta", "linux,android", "skipped", False),
            ("beta", "linux", "skipped", True),
            ("nightly", "all", "skipped", True),
        ):
            with self.subTest(build_type=build_type, platforms=platforms, signing=signing):
                result = subprocess.run(
                    ["bash", "-c", script],
                    env={
                        "PATH": os.environ["PATH"],
                        "GITHUB_STEP_SUMMARY": str(self.work / "summary"),
                        "BUILD_TYPE": build_type,
                        "PLATFORMS": platforms,
                        "ANDROID_SIGNING_RESULT": signing,
                        **{f"{name}_RESULT": "success" for name in results},
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)

    def test_only_the_protected_job_reads_the_android_update_key(self) -> None:
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        readers = [
            (path.name, line.strip())
            for path in sorted(workflows.glob("*.yml"))
            for line in path.read_text().splitlines()
            if "secrets.ANDROID_UPDATE_SIGNING_KEY" in line
        ]
        self.assertEqual([name for name, _ in readers], ["release.yml"])
        job = self.jobs["sign-android-updates"]
        self.assertEqual(job["environment"], "android-update-signing")
        self.assertIn("secrets.ANDROID_UPDATE_SIGNING_KEY", str(job["steps"]))
        # Metadata generation must look for the signatures where this job puts them.
        uploaded = next(step["with"]["name"] for step in job["steps"] if "upload-artifact" in step.get("uses", ""))
        download = next(step for step in self.jobs["publish-update-metadata"]["steps"]
                        if step.get("with", {}).get("name") == uploaded)
        self.assertEqual(download["with"]["path"], "update-signatures")
        for platform, wanted in (("all", True), ("linux,android", True), ("macos,windows", False)):
            values = {"set-metadata.outputs.platform": platform}
            self.assertEqual(evaluate_condition(download["if"], values), wanted)

        # It must sign the APKs that build-android.yml uploads.
        apks = next(step["with"]["name"] for step in job["steps"] if "download-artifact" in step.get("uses", ""))
        build = yaml.safe_load((workflows / "build-android.yml").read_text())["jobs"]
        built = [step["with"]["name"] for item in build.values() for step in item["steps"]
                 if "upload-artifact" in step.get("uses", "")]
        self.assertIn(apks, built)

    def test_only_the_protected_job_reads_the_next_android_signing_key(self) -> None:
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        readers = {path.name for path in workflows.glob("*.yml") if "secrets.ANDROID_NEXT_" in path.read_text()}
        self.assertEqual(readers, {"release.yml"})
        for name, job in self.jobs.items():
            self.assertEqual("secrets.ANDROID_NEXT_" in str(job), name == "sign-android-updates", name)

        # The update signature covers the whole file, so the re-sign comes first.
        steps = self.jobs["sign-android-updates"]["steps"]
        runs = [step.get("run", "") for step in steps]
        rotate = next(i for i, run in enumerate(runs) if "rotate_android_signing.sh" in run)
        sign = next(i for i, run in enumerate(runs) if "sign_android_update.sh sign" in run)
        self.assertLess(rotate, sign)
        lineage = runs[rotate].split("rotate_android_signing.sh ")[1].split()[0]
        self.assertTrue((ROOT / lineage).is_file(), f"{lineage} is not committed")

        # The re-signed APKs replace the built ones, and every job that publishes them waits.
        downloaded = next(step["with"] for step in steps if "download-artifact" in step.get("uses", ""))
        replaced = next(step["with"] for step in steps[sign:]
                        if step.get("with", {}).get("name") == downloaded["name"]
                        and "upload-artifact" in step.get("uses", ""))
        self.assertIs(replaced["overwrite"], True)
        self.assertEqual(replaced["path"], f"{downloaded['path']}/*.apk")
        self.assertIn("sign-android-updates", self.jobs["nightly-gate"]["needs"])
        for name in ("upload-s3", "upload-release-artifacts"):
            self.assertIn("nightly-gate", self.jobs[name]["needs"])

    def test_metadata_is_published_only_for_verified_apks(self) -> None:
        shell = self.modern_bash()
        step = next(step for step in self.jobs["publish-update-metadata"]["steps"]
                    if step["name"] == "Publish update metadata sidecars")
        script = step["run"].replace("${{ needs.set-metadata.outputs.sparkle_version }}", "123")
        verifier = self.work / "scripts/ci/sign_android_update.sh"
        verifier.parent.mkdir(parents=True)
        verifier.write_text('echo "verify $*" >>"$CALLS"\nexit "$VERIFY_EXIT"\n')
        for name, body in (
            ("gh", '[ "$2" != download ] || for f in $ASSETS; do : >"release-assets/$f"; done'),
            ("python3", 'echo metadata >>"$CALLS"; : >update-metadata/x.update.json'),
            ("aws", 'echo upload >>"$CALLS"'),
        ):
            (self.bin / name).write_text(f"#!/bin/sh\n{body}\n")
        apks = "lantern-installer.apk lantern-installer-armv7.apk"
        verified = ("verify verify update-signatures release-assets/lantern-installer-armv7.apk"
                    " release-assets/lantern-installer.apk")
        for assets, verify_exit, calls in (
            (f"{apks} lantern-installer.dmg", 0, [verified, "metadata", "upload"]),
            (apks, 1, [verified]),
            ("lantern-installer.dmg", 1, ["metadata", "upload"]),
        ):
            with self.subTest(assets=assets, verify_exit=verify_exit):
                log = self.work / "calls"
                log.write_text("")
                result = subprocess.run(
                    [shell, "-e", "-o", "pipefail", "-c", script], cwd=self.work,
                    env={**self.env, "LC_ALL": "C", "CALLS": str(log), "ASSETS": assets,
                         "VERIFY_EXIT": str(verify_exit), "APPLICATION_VERSION": "9.2.0"},
                    text=True, capture_output=True, timeout=10,
                )
                self.assertEqual(log.read_text().splitlines(), calls, result.stderr)
                self.assertEqual(result.returncode == 0, "upload" in calls, result.stderr)

    def test_android_updates_are_signed_only_for_published_channels(self) -> None:
        condition = self.jobs["sign-android-updates"]["if"]
        for build_type, build, cancelled, runs in (
            ("production", "success", False, True),
            ("beta", "success", False, True),
            ("nightly", "success", False, False),
            ("beta", "skipped", False, False),
            ("beta", "failure", False, False),
            ("beta", "success", True, False),
        ):
            with self.subTest(build_type=build_type, build=build, cancelled=cancelled):
                values = {"set-metadata.outputs.build_type": build_type, "build-android.result": build}
                self.assertEqual(evaluate_condition(condition, values, cancelled), runs)

    def test_successful_branch_nightlies_can_upload_and_notify(self) -> None:
        def eligible(job_name: str, is_test_run: str, *, cancelled: bool = False,
                     failed_job: str | None = None) -> bool:
            # Exercise the workflow's conditions with realistic nightly results.
            values = {f"{name}.result": "success" for name in self.jobs}
            for name in ("upload-google-play", "upload-testflight", "publish-update-metadata", "verify-update-service"):
                values[f"{name}.result"] = "skipped"
            values.update({
                "set-metadata.outputs.is_test_run": is_test_run,
                "set-metadata.outputs.build_type": "nightly",
            })
            if failed_job:
                values[f"{failed_job}.result"] = "failure"
            return evaluate_condition(self.jobs[job_name]["if"], values, cancelled)

        for is_test_run in ("false", "true"):
            for job in ("upload-s3", "upload-release-artifacts", "release-success-notify"):
                with self.subTest(is_test_run=is_test_run, job=job):
                    self.assertTrue(eligible(job, is_test_run))
                    self.assertFalse(eligible(job, is_test_run, cancelled=True))
                    self.assertFalse(eligible(job, is_test_run, failed_job="nightly-gate"))
            for failed_job in ("upload-s3", "upload-release-artifacts", "release-finalize"):
                with self.subTest(is_test_run=is_test_run, failed_job=failed_job):
                    self.assertFalse(eligible("release-success-notify", is_test_run, failed_job=failed_job))

    def test_only_scheduled_nightlies_and_releases_sign_windows_by_default(self) -> None:
        expression = self.jobs["set-metadata"]["outputs"]["sign_windows"]
        self.assertTrue(expression.startswith("${{") and expression.endswith("}}"))

        def signs(build_type: str, event: str, sign_windows: str = "") -> bool:
            values = {
                "steps.meta.outputs.build_type": build_type,
                "github.event_name": event,
                "github.event.inputs.sign_windows": sign_windows,
            }
            condition = expression[3:-2]
            for name, value in values.items():
                condition = condition.replace(name, repr(value))
            condition = condition.replace("&&", " and ").replace("||", " or ")
            return eval(condition, {"__builtins__": {}}, {})

        self.assertTrue(signs("nightly", "schedule"))
        self.assertFalse(signs("nightly", "workflow_dispatch"))
        self.assertFalse(signs("nightly", "workflow_dispatch", "false"))
        self.assertTrue(signs("nightly", "workflow_dispatch", "true"))
        for build_type in ("beta", "production"):
            self.assertTrue(signs(build_type, "push"))

        # Every Windows candidate gets a runtime check: the signed-candidate
        # startup check when signed, the installer smoke suite when not.
        build = self.jobs["build-windows"]["with"]
        unsigned = "${{ needs.set-metadata.outputs.sign_windows != 'true' }}"
        self.assertEqual(build["skip_signing"], unsigned)
        self.assertEqual(build["run_installer_smoke"], unsigned)
        signed = "${{ needs.set-metadata.outputs.sign_windows }}"
        self.assertEqual(self.jobs["upload-release-artifacts"]["env"]["WINDOWS_SIGNED"], signed)
        step = next(s for s in self.jobs["release-success-notify"]["steps"] if s["name"] == "Format Slack message")
        self.assertEqual(step["env"]["WINDOWS_SIGNED"], signed)

    def test_unsigned_windows_nightly_messages_link_the_versioned_installer(self) -> None:
        filename = "lantern-installer-nightly.exe"
        versioned = f"https://s3.amazonaws.com/release-test/releases/nightly/9.2.0/{filename}"
        latest = f"https://s3.amazonaws.com/release-test/releases/nightly/latest/{filename}"
        for message_format in ("slack", "release-notes"):
            for signed in ("true", "false"):
                with self.subTest(message_format=message_format, signed=signed):
                    result = subprocess.run(
                        ["bash", str(ROOT / "scripts/ci/format.sh"), message_format],
                        cwd=self.work,
                        env={
                            **self.env, "BUILD_TYPE": "nightly", "IS_TEST_RUN": "false",
                            "PLATFORM": "windows,android", "GITHUB_REF_NAME": "main",
                            "WINDOWS_SIGNED": signed,
                            "WORKFLOW_URL": "https://github.com/getlantern/lantern/actions/runs/123",
                        },
                        text=True, capture_output=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.count(latest), 1 if signed == "true" else 0)
                    self.assertIn(versioned, result.stdout)
                    # Other platforms still use their latest/ aliases.
                    self.assertIn("releases/nightly/latest/lantern-installer-nightly.apk", result.stdout)

    def test_incomplete_candidate_set_blocks_all_uploads(self) -> None:
        directory = self.work / "lantern-installer-dmg"
        directory.mkdir()
        for build_type in ("production", "beta", "nightly"):
            with self.subTest(build_type=build_type):
                (self.work / "commands.jsonl").write_text("")
                suffix = "" if build_type == "production" else f"-{build_type}"
                (directory / f"lantern-installer{suffix}.dmg").write_bytes(b"installer")
                result = self.run_s3_upload(build_type, "macos,windows")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Required windows release artifact is missing", result.stderr)
                self.assertEqual(self.commands(), [])
                result = self.run_step(
                    "Upload artifacts to GitHub Release", job="upload-release-artifacts",
                    BUILD_TYPE=build_type, PLATFORM="macos,windows",
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Required windows release artifact is missing", result.stderr)
                self.assertEqual(self.commands(), [])

    def test_missing_arm64_package_blocks_all_github_uploads(self) -> None:
        for suffix in ("", "-arm64"):
            for extension, directory_suffix in (("deb", "deb"), ("rpm", "rpm"), ("pkg.tar.zst", "pkg")):
                if suffix == "-arm64" and extension == "pkg.tar.zst":
                    continue
                directory = self.work / f"lantern-installer-{directory_suffix}{suffix}"
                directory.mkdir()
                (directory / f"lantern-installer{suffix}.{extension}").write_bytes(b"installer")
        result = self.run_step(
            "Upload artifacts to GitHub Release", job="upload-release-artifacts",
            PLATFORM="linux", LINUX_ARCH="all",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lantern-installer-arm64.pkg.tar.zst", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_complete_candidates_upload_to_github(self) -> None:
        for extension in ("dmg", "exe"):
            directory = self.work / f"lantern-installer-{extension}"
            directory.mkdir()
            (directory / f"lantern-installer.{extension}").write_bytes(b"installer")
        result = self.run_step(
            "Upload artifacts to GitHub Release", job="upload-release-artifacts",
            PLATFORM="macos,windows",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.commands(), [
            ["gh", "release", "upload", "v9.2.0", f"lantern-installer-{extension}/lantern-installer.{extension}", "--clobber"]
            for extension in ("dmg", "exe")
        ])

    def test_missing_requested_github_artifact_fails_for_every_channel(self) -> None:
        for build_type in ("production", "beta", "nightly"):
            with self.subTest(build_type=build_type):
                result = self.run_step(
                    "Upload artifacts to GitHub Release", job="upload-release-artifacts",
                    BUILD_TYPE=build_type, PLATFORM="windows",
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Required windows release artifact is missing", result.stderr)
                self.assertEqual(self.commands(), [])

    def test_failed_upload_does_not_promote_nightly_alias(self) -> None:
        directory = self.work / "lantern-installer-apk"
        directory.mkdir()
        for name in ("lantern-installer-nightly.apk", "lantern-installer-nightly-armv7.apk"):
            (directory / name).write_bytes(b"installer")
        result = self.run_s3_upload("nightly", "android", FAIL_COMMAND="aws")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.commands()), 1)
        self.assertIn("/nightly/9.2.0/", self.commands()[0][4])

    def test_failed_checksum_blocks_upload(self) -> None:
        directory = self.work / "lantern-installer-apk"
        directory.mkdir()
        for name in ("lantern-installer.apk", "lantern-installer-armv7.apk"):
            (directory / name).write_bytes(b"installer")
        checksum = self.bin / "sha256sum"
        checksum.write_text("#!/bin/sh\nexit 1\n")
        checksum.chmod(0o755)
        result = self.run_s3_upload("production", "android")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.commands(), [])

    def test_linux_uploads_respect_architecture_and_legacy_directory(self) -> None:
        expected = {"amd64": set(), "arm64": set()}
        for arch, suffix in (("amd64", ""), ("arm64", "-arm64")):
            for extension, directory_suffix in (("deb", "deb"), ("rpm", "rpm"), ("pkg.tar.zst", "pkg")):
                directory = self.work / f"lantern-installer-{directory_suffix}{suffix}"
                directory.mkdir()
                filename = f"lantern-installer{suffix}.{extension}"
                (directory / filename).write_bytes(b"installer")
                expected[arch].add(filename)

        for arch in ("amd64", "arm64", "all"):
            with self.subTest(arch=arch):
                wanted = expected[arch] if arch != "all" else expected["amd64"] | expected["arm64"]
                (self.work / "commands.jsonl").write_text("")
                result = self.run_s3_upload("production", "linux", LINUX_ARCH=arch)
                self.assertEqual(result.returncode, 0, result.stderr)
                filenames = {Path(command[3]).name for command in self.commands()}
                self.assertEqual(filenames, wanted)

                (self.work / "commands.jsonl").write_text("")
                result = self.run_step(
                    "Upload artifacts to GitHub Release", job="upload-release-artifacts",
                    PLATFORM="linux", LINUX_ARCH=arch,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                filenames = {Path(command[4]).name for command in self.commands()}
                self.assertEqual(filenames, wanted)

    def test_publication_and_success_notification_wait_for_verification(self) -> None:
        publish = next(step for step in self.jobs["release-finalize"]["steps"] if step.get("id") == "publish")
        self.assertIn("needs.verify-release-assets.result == 'success'", publish["if"])
        notify = self.jobs["release-success-notify"]
        self.assertIn("verify-update-service", notify["needs"])
        self.assertIn("needs.verify-update-service.result == 'success'", notify["if"])


    def test_gitlab_upload_runs_for_verified_production_and_beta(self) -> None:
        # A skipped job fails silently. Beta and partial builds skip ancestors,
        # so without always() the upload would never run for them.
        job = self.jobs["upload-gitlab"]
        self.assertIn("release-finalize", job["needs"])
        for condition in (
            "always() && !cancelled()",
            "needs.release-finalize.result == 'success'",
            "needs.release-finalize.outputs.published == 'true'",
            "needs.set-metadata.outputs.build_type == 'production'",
            "needs.set-metadata.outputs.build_type == 'beta'",
        ):
            self.assertIn(condition, job["if"])

if __name__ == "__main__":
    unittest.main()
