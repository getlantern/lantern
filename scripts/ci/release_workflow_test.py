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

# Stands in for the GitLab API. FAKE_RESPONSES maps "METHOD /path?query" to
# [status, body] pairs consumed in order; unlisted GETs are 404s and other
# methods succeed. Each call is logged as ["curl", method, path, data, args].
FAKE_CURL = '''
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
method, output, data = "GET", None, None
for flag, value in zip(args, args[1:]):
    if flag == "-X":
        method = value
    elif flag == "-o":
        output = value
    elif flag == "--data":
        data = json.loads(value)
path = args[-1].removeprefix(os.environ["GITLAB_API"])
with open(os.environ["COMMAND_LOG"], "a") as log:
    log.write(json.dumps(["curl", method, path, data, args]) + "\\n")
key = f"{method} {path}"
responses = Path(os.environ["FAKE_RESPONSES"])
table = json.loads(responses.read_text()) if responses.exists() else {}
queue = table.get(key, [])
if queue:
    status, body = queue.pop(0)
    responses.write_text(json.dumps(table))
else:
    status, body = (404, "") if method == "GET" else (201, "{}")
if output:
    Path(output).write_text(body)
print(status, end="")
'''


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
        curl = self.bin / "curl"
        curl.write_text(f"#!{sys.executable}\n" + FAKE_CURL)
        curl.chmod(0o755)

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

    def run_metadata(self, tag: str, existing_tags: tuple[str, ...] = ()) -> tuple[subprocess.CompletedProcess, dict[str, str]]:
        # The Linux runner uses Bash 4+; macOS's system Bash lacks associative arrays.
        shell = None
        for candidate in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash"):
            if candidate and Path(candidate).is_file():
                version = subprocess.run(
                    [candidate, "-c", "test ${BASH_VERSINFO[0]} -ge 4"],
                    capture_output=True, timeout=10,
                )
                if version.returncode == 0:
                    shell = candidate
                    break
        if shell is None:
            self.skipTest("release metadata requires Bash 4 or newer")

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
            condition = re.sub(
                r"needs\.([\w.-]+)", lambda match: repr(values[match[1]]),
                self.jobs[job_name]["if"],
            )
            condition = condition.replace("always()", "True").replace("cancelled()", str(cancelled))
            condition = re.sub(r"!(?!=)", " not ", condition).replace("&&", " and ").replace("||", " or ")
            return eval(" ".join(condition.split()), {"__builtins__": {}}, {})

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

    def run_gitlab_upload(
        self, build_type: str = "production", platforms: str = "macos,windows",
        version: str = "9.2.0", responses: dict | None = None, **env: str,
    ) -> subprocess.CompletedProcess:
        (self.work / "responses.json").write_text(json.dumps(responses or {}))
        environment = {
            **self.env, "GITLAB_API": "https://gitlab.test/api/v4",
            "GITLAB_PROJECT": "123", "GITLAB_TOKEN": "t", "GITLAB_RETRY_DELAY": "0",
            "FAKE_RESPONSES": str(self.work / "responses.json"), **env,
        }
        environment = {k: v for k, v in environment.items() if v is not None}
        return subprocess.run(
            ["bash", str(ROOT / "scripts/ci/publish-to-gitlab.sh"),
             build_type, version, "lantern-installer", platforms],
            cwd=self.work, env=environment, text=True, capture_output=True, timeout=10,
        )

    def gitlab_calls(self, method: str | None = None) -> list[list]:
        return [
            command[1:] for command in self.commands()
            if command[0] == "curl" and method in (None, command[1])
        ]

    def write_installers(self, *names: str) -> None:
        for name in names:
            extension = name.split(".", 1)[1]
            directory = self.work / f"lantern-installer-{extension.split('.')[0]}"
            directory.mkdir(exist_ok=True)
            (directory / name).write_bytes(b"installer")

    def write_all_installers(self, channel: str = "") -> None:
        base = f"lantern-installer{channel}"
        self.write_installers(
            f"{base}.dmg", f"{base}.exe", f"{base}.ipa", f"{base}.apk", f"{base}-armv7.apk",
        )
        for arch, suffix in (("amd64", ""), ("arm64", "-arm64")):
            for extension in ("deb", "rpm", "pkg.tar.zst"):
                directory = self.work / f"lantern-installer-{extension.split('.')[0]}-{arch}"
                directory.mkdir(exist_ok=True)
                (directory / f"{base}{suffix}.{extension}").write_bytes(b"installer")

    PACKAGES = "GET /projects/123/packages?package_type=generic&package_name=lantern&package_version=9.2.0"
    PACKAGE_FILES = "GET /projects/123/packages/7/package_files?per_page=100&page=1"

    def test_gitlab_production_uploads_every_selected_file(self) -> None:
        self.write_installers("lantern-installer.dmg", "lantern-installer.exe")
        result = self.run_gitlab_upload()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in self.gitlab_calls("PUT")], [
            f"/projects/123/packages/generic/lantern/9.2.0/lantern-installer.{extension}"
            for extension in ("dmg", "exe")
        ])

    def test_gitlab_beta_uses_beta_package_and_suffixed_names(self) -> None:
        self.write_installers("lantern-installer-beta.dmg")
        result = self.run_gitlab_upload("beta", "macos", version="9.2.0-beta.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in self.gitlab_calls("PUT")], [
            "/projects/123/packages/generic/lantern-beta/9.2.0-beta.1/lantern-installer-beta.dmg",
        ])

    def test_gitlab_rejects_nightly(self) -> None:
        self.write_installers("lantern-installer-nightly.dmg")
        result = self.run_gitlab_upload("nightly", "macos")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.gitlab_calls(), [])

    def test_gitlab_missing_artifact_blocks_all_uploads(self) -> None:
        self.write_installers("lantern-installer.dmg")
        result = self.run_gitlab_upload()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::", result.stderr)
        self.assertIn("lantern-installer.exe", result.stderr)
        self.assertEqual(self.gitlab_calls("PUT"), [])

    def test_gitlab_skips_files_already_uploaded_with_the_same_sha(self) -> None:
        self.write_installers("lantern-installer.dmg", "lantern-installer.exe")
        checksum = hashlib.sha256(b"installer").hexdigest()
        result = self.run_gitlab_upload(responses={
            self.PACKAGES: [[200, '[{"id":7}]']],
            self.PACKAGE_FILES: [[200, json.dumps([
                {"file_name": "lantern-installer.dmg", "file_sha256": checksum},
            ])]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in self.gitlab_calls("PUT")], [
            "/projects/123/packages/generic/lantern/9.2.0/lantern-installer.exe",
        ])

    def test_gitlab_reuploads_files_whose_sha_changed(self) -> None:
        self.write_installers("lantern-installer.dmg", "lantern-installer.exe")
        result = self.run_gitlab_upload(responses={
            self.PACKAGES: [[200, '[{"id":7}]']],
            self.PACKAGE_FILES: [[200, json.dumps([
                {"file_name": "lantern-installer.dmg", "file_sha256": "0" * 64},
            ])]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 2)

    def test_gitlab_retries_transient_errors(self) -> None:
        self.write_installers("lantern-installer.dmg")
        dmg = "PUT /projects/123/packages/generic/lantern/9.2.0/lantern-installer.dmg"
        result = self.run_gitlab_upload(platforms="macos", responses={
            dmg: [[503, ""], [429, ""], [201, "{}"]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 3)

    def test_gitlab_auth_errors_fail_without_retry(self) -> None:
        self.write_installers("lantern-installer.dmg")
        dmg = "/projects/123/packages/generic/lantern/9.2.0/lantern-installer.dmg"
        result = self.run_gitlab_upload(platforms="macos", responses={
            f"PUT {dmg}": [[401, '{"message":"401 Unauthorized"}']],
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::", result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 1)
        self.assertIn("401", result.stderr)
        self.assertIn(dmg, result.stderr)

    def test_gitlab_missing_credentials_fail_before_any_request(self) -> None:
        self.write_installers("lantern-installer.dmg")
        for variable in ("GITLAB_TOKEN", "GITLAB_PROJECT"):
            with self.subTest(variable=variable):
                (self.work / "commands.jsonl").write_text("")
                result = self.run_gitlab_upload(platforms="macos", **{variable: None})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("::error::", result.stderr)
                self.assertIn(variable, result.stderr)
                self.assertEqual(self.gitlab_calls(), [])

    PROJECT = {"GET /projects/123": [[200, '{"default_branch":"main"}']]}

    def test_gitlab_full_production_creates_release_with_permalink_links(self) -> None:
        self.write_all_installers()
        result = self.run_gitlab_upload(platforms="all", responses=self.PROJECT)
        self.assertEqual(result.returncode, 0, result.stderr)
        uploaded = [call[1].rsplit("/", 1)[1] for call in self.gitlab_calls("PUT")]
        self.assertEqual(len(uploaded), 11)
        releases = [call for call in self.gitlab_calls("POST") if call[1] == "/projects/123/releases"]
        self.assertEqual(len(releases), 1)
        release = releases[0][2]
        self.assertEqual(release["tag_name"], "v9.2.0")
        self.assertEqual(release["ref"], "main")
        self.assertIn("https://github.com/getlantern/lantern/releases/tag/v9.2.0", release["description"])
        self.assertEqual([link["name"] for link in release["assets"]["links"]], uploaded)
        for link in release["assets"]["links"]:
            self.assertEqual(link["direct_asset_path"], "/" + link["name"])
            self.assertEqual(link["link_type"], "package")
            self.assertTrue(link["url"].endswith(f"/packages/generic/lantern/9.2.0/{link['name']}"))

    def test_gitlab_existing_release_only_gains_missing_links(self) -> None:
        self.write_all_installers()
        result = self.run_gitlab_upload(platforms="all", responses={
            **self.PROJECT,
            "GET /projects/123/releases/v9.2.0": [[200, '{"tag_name":"v9.2.0"}']],
            "GET /projects/123/releases/v9.2.0/assets/links?per_page=100": [
                [200, '[{"name":"lantern-installer.dmg"}]'],
            ],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = self.gitlab_calls("POST")
        self.assertNotIn("/projects/123/releases", [call[1] for call in posts])
        linked = [call[2]["name"] for call in posts if call[1] == "/projects/123/releases/v9.2.0/assets/links"]
        self.assertEqual(len(linked), 10)
        self.assertNotIn("lantern-installer.dmg", linked)

    def test_gitlab_partial_release_skips_release(self) -> None:
        for platforms, linux_arch in (("macos,windows", "all"), ("all", "amd64")):
            with self.subTest(platforms=platforms, linux_arch=linux_arch):
                self.write_all_installers()
                (self.work / "commands.jsonl").write_text("")
                result = self.run_gitlab_upload(
                    platforms=platforms, responses=self.PROJECT, LINUX_ARCH=linux_arch,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(self.gitlab_calls("PUT"))
                self.assertFalse([call for call in self.gitlab_calls() if "/releases" in call[1]])

    def test_gitlab_beta_never_creates_release(self) -> None:
        self.write_all_installers("-beta")
        result = self.run_gitlab_upload("beta", "all", responses=self.PROJECT)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse([call for call in self.gitlab_calls() if "/releases" in call[1]])


    def test_gitlab_requests_have_timeouts(self) -> None:
        self.write_installers("lantern-installer.dmg")
        result = self.run_gitlab_upload(platforms="macos")
        self.assertEqual(result.returncode, 0, result.stderr)
        for call in self.gitlab_calls():
            self.assertIn("--max-time", call[3])
            self.assertIn("--connect-timeout", call[3])

    def test_gitlab_release_keeps_github_publication_time(self) -> None:
        self.write_all_installers()
        result = self.run_gitlab_upload(
            platforms="all", responses=self.PROJECT, RELEASED_AT="2026-11-30T12:00:00Z",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        release = next(call[2] for call in self.gitlab_calls("POST") if call[1] == "/projects/123/releases")
        self.assertEqual(release["released_at"], "2026-11-30T12:00:00Z")

    def test_gitlab_unreadable_project_explains_the_failure(self) -> None:
        for label, responses in (
            ("missing", {}),
            ("empty", {"GET /projects/123": [[200, '{"default_branch":null}']]}),
        ):
            with self.subTest(label=label):
                self.write_all_installers()
                result = self.run_gitlab_upload(platforms="all", responses=responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("::error::", result.stderr)
                self.assertIn("GitLab project 123", result.stderr)
                self.assertFalse([call for call in self.gitlab_calls("POST") if call[1] == "/projects/123/releases"])

    PRODUCTION_LIST = "GET /projects/123/packages?package_type=generic&package_name=lantern&per_page=100&page=1"
    BETA_LIST = "GET /projects/123/packages?package_type=generic&package_name=lantern-beta&per_page=100&page=1"

    def packages(self, *entries: tuple[int, str, str]) -> list:
        return [[200, json.dumps([{"id": i, "name": n, "version": v} for i, n, v in entries])]]

    def test_gitlab_production_prunes_old_releases_and_superseded_betas(self) -> None:
        self.write_installers("lantern-installer.dmg")
        result = self.run_gitlab_upload(platforms="macos", version="10.0.5", responses={
            # GitLab matches package_name loosely, so betas appear here too.
            self.PRODUCTION_LIST: self.packages(
                (1, "lantern", "10.0.2"), (2, "lantern", "10.0.3"), (3, "lantern", "10.0.10"),
                (4, "lantern", "10.0.5"), (9, "lantern-beta", "10.0.5-beta.1"),
            ),
            self.BETA_LIST: self.packages(
                (9, "lantern-beta", "10.0.5-beta.1"), (10, "lantern-beta", "10.0.11-beta.1"),
                (11, "lantern-beta", "10.0.3-beta-10"),
            ),
            # Partial releases have packages but no GitLab release,
            # and GitLab answers a DELETE of a missing release with 403.
            "GET /projects/123/releases/v10.0.2": [[200, '{"tag_name":"v10.0.2"}']],
            "DELETE /projects/123/releases/v10.0.3": [[403, '{"message":"403 Forbidden"}']],
        }, GITLAB_KEEP_RELEASES="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(call[1] for call in self.gitlab_calls("DELETE")), [
            "/projects/123/packages/1", "/projects/123/packages/11",
            "/projects/123/packages/2", "/projects/123/packages/9",
            "/projects/123/releases/v10.0.2",
        ])

    def test_gitlab_beta_prunes_only_betas_not_newer_than_production(self) -> None:
        self.write_installers("lantern-installer-beta.dmg")
        result = self.run_gitlab_upload("beta", "macos", version="10.0.6-beta.2", responses={
            self.PRODUCTION_LIST: self.packages(
                (1, "lantern", "10.0.4"), (4, "lantern", "10.0.5"),
            ),
            self.BETA_LIST: self.packages(
                (9, "lantern-beta", "10.0.5-beta.1"), (10, "lantern-beta", "10.0.6-beta.1"),
                (12, "lantern-beta", "10.0.6-beta.2"),
            ),
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in self.gitlab_calls("DELETE")], [
            "/projects/123/packages/9",
        ])

    def test_gitlab_prune_treats_missing_as_already_deleted(self) -> None:
        self.write_installers("lantern-installer.dmg")
        result = self.run_gitlab_upload(platforms="macos", version="10.0.5", responses={
            self.PRODUCTION_LIST: self.packages(
                (1, "lantern", "10.0.1"), (4, "lantern", "10.0.5"),
            ),
            "GET /projects/123/releases/v10.0.1": [[200, '{"tag_name":"v10.0.1"}']],
            "DELETE /projects/123/releases/v10.0.1": [[404, '{"message":"404 Not found"}']],
            "DELETE /projects/123/packages/1": [[404, '{"message":"404 Not found"}']],
        }, GITLAB_KEEP_RELEASES="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("DELETE")), 2)

    def test_gitlab_prune_keeps_the_release_behind_latest(self) -> None:
        self.write_installers("lantern-installer.dmg")
        result = self.run_gitlab_upload(platforms="macos", version="10.0.4", responses={
            # Three newer partial releases must not push out the last full one.
            self.PRODUCTION_LIST: self.packages(
                (1, "lantern", "10.0.1"), (2, "lantern", "10.0.2"),
                (3, "lantern", "10.0.3"), (4, "lantern", "10.0.4"),
            ),
            "GET /projects/123/releases?per_page=1": [[200, '[{"tag_name":"v10.0.1"}]']],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.gitlab_calls("DELETE"), [])

    def test_gitlab_prune_reads_every_page(self) -> None:
        self.write_installers("lantern-installer.dmg")
        betas = [(100 + i, "lantern-beta", f"10.0.9-beta.{i}") for i in range(100)]
        result = self.run_gitlab_upload(platforms="macos", version="10.0.5", responses={
            self.PRODUCTION_LIST: self.packages(*betas),
            self.PRODUCTION_LIST.removesuffix("&page=1") + "&page=2": self.packages(
                (1, "lantern", "10.0.4"), (4, "lantern", "10.0.5"),
            ),
        }, GITLAB_KEEP_RELEASES="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("/projects/123/packages/1", [call[1] for call in self.gitlab_calls("DELETE")])

    def test_gitlab_compares_against_the_file_gitlab_serves(self) -> None:
        self.write_installers("lantern-installer.dmg")
        checksum = hashlib.sha256(b"installer").hexdigest()
        result = self.run_gitlab_upload(platforms="macos", responses={
            self.PACKAGES: [[200, '[{"id":7}]']],
            # GitLab serves the newest upload of a name, here a rebuild.
            self.PACKAGE_FILES: [[200, json.dumps([
                {"id": 1, "file_name": "lantern-installer.dmg", "file_sha256": checksum},
                {"id": 2, "file_name": "lantern-installer.dmg", "file_sha256": "0" * 64},
            ])]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 1)

    def test_gitlab_ignores_files_pending_deletion(self) -> None:
        self.write_installers("lantern-installer.dmg")
        checksum = hashlib.sha256(b"installer").hexdigest()
        result = self.run_gitlab_upload(platforms="macos", responses={
            self.PACKAGES: [[200, '[{"id":7}]']],
            self.PACKAGE_FILES: [[200, json.dumps([
                {"id": 1, "file_name": "lantern-installer.dmg", "file_sha256": "0" * 64},
                {"id": 2, "file_name": "lantern-installer.dmg", "file_sha256": checksum,
                 "status": "pending_destruction"},
            ])]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 1)

    def test_gitlab_reads_every_page_of_package_files(self) -> None:
        self.write_installers("lantern-installer.dmg")
        checksum = hashlib.sha256(b"installer").hexdigest()
        old = [{"id": i, "file_name": "lantern-installer.dmg", "file_sha256": checksum} for i in range(100)]
        result = self.run_gitlab_upload(platforms="macos", responses={
            self.PACKAGES: [[200, '[{"id":7}]']],
            # The newest upload, which GitLab serves, is on the second page.
            self.PACKAGE_FILES: [[200, json.dumps(old)]],
            self.PACKAGE_FILES.removesuffix("&page=1") + "&page=2": [[200, json.dumps([
                {"id": 100, "file_name": "lantern-installer.dmg", "file_sha256": "0" * 64},
            ])]],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.gitlab_calls("PUT")), 1)

    def test_gitlab_uploads_never_overlap(self) -> None:
        # Beta pruning must not race a production run publishing a new latest.
        concurrency = self.jobs["upload-gitlab"]["concurrency"]
        self.assertEqual(concurrency["group"], "upload-gitlab")
        self.assertIs(concurrency["cancel-in-progress"], False)
        # Without a queue, a third upload would replace the pending one.
        self.assertEqual(concurrency["queue"], "max")

    def test_release_tooling_tests_run_on_pull_requests(self) -> None:
        # Preflight and PR checks share one test list so they cannot drift.
        script = "./scripts/ci/test-release-tooling.sh"
        preflight = next(s for s in self.jobs["preflight"]["steps"] if s.get("name") == "Test release tooling")
        self.assertIn(script, preflight["run"])
        config = yaml.safe_load((ROOT / ".github/workflows/ci-config.yml").read_text())
        steps = [step.get("run", "") for step in config["jobs"]["validate"]["steps"]]
        self.assertTrue(any(script in run for run in steps))
        # PyYAML parses the bare `on` key as True.
        paths = config[True]["pull_request"]["paths"]
        self.assertIn("scripts/ci/**", paths)
        self.assertIn("scripts/requirements.txt", paths)

    def test_gitlab_upload_waits_for_verified_production_or_beta(self) -> None:
        job = self.jobs["upload-gitlab"]
        self.assertIn("release-finalize", job["needs"])
        self.assertIn("needs.release-finalize.outputs.published == 'true'", job["if"])
        # Beta and partial builds skip ancestors; without always() so would this.
        self.assertIn("always() && !cancelled()", job["if"])
        self.assertIn("needs.release-finalize.result == 'success'", job["if"])
        self.assertLessEqual(job["timeout-minutes"], 60)
        self.assertIn("'production'", job["if"])
        self.assertIn("'beta'", job["if"])
        self.assertNotIn("nightly", job["if"])

    def test_no_job_waits_on_gitlab_upload(self) -> None:
        for name, job in self.jobs.items():
            needs = job.get("needs", [])
            self.assertNotIn("upload-gitlab", [needs] if isinstance(needs, str) else needs, name)

    def test_gitlab_upload_runs_the_script_with_credentials(self) -> None:
        job = self.jobs["upload-gitlab"]
        self.assertEqual(job["env"]["GITLAB_PROJECT"], "${{ vars.GITLAB_PROJECT }}")
        step = next(step for step in job["steps"] if step.get("name") == "Upload to GitLab")
        self.assertEqual(step["env"]["GITLAB_TOKEN"], "${{ secrets.GITLAB_TOKEN }}")
        self.assertIn("./scripts/ci/publish-to-gitlab.sh", step["run"])
        self.assertIn("RELEASED_AT", step["run"])
        self.assertEqual(step["env"]["GH_TOKEN"], "${{ github.token }}")

if __name__ == "__main__":
    unittest.main()
