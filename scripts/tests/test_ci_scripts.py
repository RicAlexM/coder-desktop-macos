"""Regression tests for the fork's release and Swift tracing tools."""

import base64
import contextlib
import importlib.util
import json
import os
import plistlib
import runpy
import shlex
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
RELEASE = SCRIPTS / "fork-release"
sys.path.insert(0, str(RELEASE))
import plan
import test_plan
import validate


def load_script(filename, name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


proto = load_script("prepare-codeql-proto.py", "prepare_proto")
replay = load_script("replay-codeql-swift.py", "replay_swift")


class TemporaryTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve()

    def run_script(self, path, args, env=None):
        with patch.object(sys, "argv", [str(path), *map(str, args)]):
            with patch.dict(os.environ, env or {}):
                runpy.run_path(str(path), run_name="__main__")


class InstallerShutdownTests(TemporaryTest):
    def run_shutdown(self, functions, expect_success):
        command = f"""
set -euo pipefail
source "$1"
sleep() {{ :; }}
coder_client_pids() {{ return 0; }}
{functions}
wait_for_coder_shutdown
"""
        result = subprocess.run(
            ["bash", "-c", command, "shutdown-test", str(RELEASE / "wait-for-coder-shutdown.sh")],
            cwd=self.root, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode == 0, expect_success, result.stderr)
        return result

    def test_waits_for_app_and_stops_only_a_verified_daemon(self):
        self.run_shutdown("""
coder_client_running() { return 1; }
coder_daemon_pids() { if [[ ! -f stopped ]]; then printf '42\n'; fi; }
coder_daemon_is_owned() { [[ "$1" == 42 ]]; }
signal_coder_daemon() { printf '%s\n' "$1" > stopped; }
""", True)
        self.assertEqual((self.root / "stopped").read_text().strip(), "42")

    def test_running_app_is_never_force_stopped(self):
        result = self.run_shutdown("""
coder_client_running() { return 0; }
coder_daemon_pids() { printf '42\n'; }
coder_daemon_is_owned() { return 0; }
signal_coder_daemon() { touch stopped; }
""", False)
        self.assertIn("still running", result.stderr)
        self.assertFalse((self.root / "stopped").exists())

    def test_requests_normal_quit_in_every_login_before_installing(self):
        self.run_shutdown("""
coder_client_pids() {
    for pid in 42 43; do
        if [[ ! -f "quit-$pid" ]]; then printf '%s\n' "$pid"; fi
    done
    return 0
}
request_coder_client_quit() { touch "quit-$1"; }
coder_daemon_pids() { return 0; }
""", True)
        self.assertTrue((self.root / "quit-42").exists())
        self.assertTrue((self.root / "quit-43").exists())

    def test_stuck_client_blocks_install_even_after_normal_quit_request(self):
        result = self.run_shutdown("""
coder_client_pids() { printf '42\n'; }
request_coder_client_quit() { touch "quit-$1"; }
coder_daemon_pids() { printf '99\n'; }
signal_coder_daemon() { touch stopped; }
""", False)
        self.assertIn("still running", result.stderr)
        self.assertTrue((self.root / "quit-42").exists())
        self.assertFalse((self.root / "stopped").exists())

    def test_unverified_or_stuck_daemon_does_not_allow_install(self):
        result = self.run_shutdown("""
coder_client_running() { return 1; }
coder_daemon_pids() { printf '42\n'; }
coder_daemon_is_owned() { return 1; }
signal_coder_daemon() { touch stopped; }
""", False)
        self.assertIn("did not stop", result.stderr)
        self.assertFalse((self.root / "stopped").exists())


class ArchiveInputsTests(TemporaryTest):
    def test_reuse_allows_unit_test_changes_but_requires_unchanged_app_and_project(self):
        def commit():
            subprocess.run(["git", "add", "."], cwd=self.root, check=True)
            subprocess.run(["git", "-c", "user.name=Archive Test", "-c", "user.email=test@example.invalid",
                            "commit", "-qm", "fixture"], cwd=self.root, check=True)
            return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()

        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True)
        paths = [self.root / "Coder-Desktop" / target for target in (
            "Coder-DesktopTests/Test.swift", "Coder-Desktop/App.swift", "project.yml",
        )]
        paths.append(self.root / "scripts" / "fork-release" / "plan.py")
        for path in paths:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("original")
        baseline = commit()
        paths[0].write_text("updated test")
        test_only = commit()
        with contextlib.chdir(self.root):
            self.assertFalse(plan.archive_inputs_changed(baseline, test_only))
            for path in paths[1:]:
                path.write_text("updated build input")
                changed = commit()
                self.assertTrue(plan.archive_inputs_changed(test_only, changed))
                path.write_text("original")
                commit()


class AppcastTests(TemporaryTest):
    def test_feed_contains_version_and_signed_https_installer(self):
        pkg = self.root / "Coder-Desktop-Fork-v0.8.6-rev.1.pkg"
        pkg.write_bytes(b"test installer")
        signature = base64.b64encode(bytes(range(64))).decode()
        self.run_script(RELEASE / "appcast.py", [pkg, signature], {
            "RELEASE_TAG": "v0.8.6-rev.1", "BUILD_VERSION": "0.8.6.10001",
        })
        item = ET.parse(self.root / "appcast.xml").find("channel/item")
        namespace = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
        self.assertEqual(item.findtext(namespace + "version"), "0.8.6.10001")
        self.assertEqual(item.findtext(namespace + "shortVersionString"), "0.8.6-rev.1")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.attrib[namespace + "edSignature"], signature)
        self.assertEqual(enclosure.attrib["length"], str(pkg.stat().st_size))
        self.assertTrue(enclosure.attrib["url"].startswith("https://github.com/"))

    def test_invalid_signature_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "Invalid Sparkle signature"):
            self.run_script(RELEASE / "appcast.py", [self.root / "x.pkg", "YQ=="])


class ConfigureTests(TemporaryTest):
    def test_disposable_checkout_keeps_coder_cli_trust(self):
        archive = self.root / "source.tar"
        with archive.open("wb") as output:
            subprocess.run(["git", "archive", "HEAD"], cwd=ROOT, stdout=output, check=True)
        checkout = self.root / "checkout"
        checkout.mkdir()
        with tarfile.open(archive) as contents:
            contents.extractall(checkout, filter="data")
        key = base64.b64encode(bytes(range(32))).decode()
        with contextlib.chdir(checkout):
            self.run_script(RELEASE / "configure.py", [], {
                "FORK_RELEASE_VERSION": "0.8.6-rev.1", "SPARKLE_PUBLIC_KEY": key,
            })
        app = checkout / "Coder-Desktop/Coder-Desktop"
        with (app / "Info.plist").open("rb") as file:
            info = plistlib.load(file)
        self.assertEqual(info["ForkReleaseVersion"], "0.8.6-rev.1")
        self.assertEqual(info["SUPublicEDKey"], key)
        self.assertTrue(info["SURequireSignedFeed"])
        self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["coder"])
        self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLName"], "dev.ricalexm.coderdesktop")
        self.assertTrue(info["MigrateLegacyForkSyncState"])
        self.assertEqual(info["CFBundleDisplayName"], "Coder Desktop")
        validator = (checkout / "Coder-Desktop/VPNLib/Validate.swift").read_text()
        self.assertIn('expectedTeamIdentifier = "4399GN35BJ"', validator)
        self.assertIn('xpcPeerTeamIdentifier = "P5Z5G4224Y"', validator)
        helper = checkout / "Coder-Desktop/Coder-DesktopHelper/dev.ricalexm.coderdesktop.Helper.plist"
        with helper.open("rb") as file:
            self.assertIn("Coder Desktop.app", plistlib.load(file)["Program"])

    def test_bad_version_and_key_are_rejected(self):
        for version, key, message in [
            ("invalid", "YQ==", "Invalid fork version"),
            ("0.8.6-rev.1", "YQ==", "Invalid Sparkle public key"),
        ]:
            with self.subTest(version=version):
                with self.assertRaisesRegex(ValueError, message):
                    self.run_script(RELEASE / "configure.py", [], {
                        "FORK_RELEASE_VERSION": version, "SPARKLE_PUBLIC_KEY": key,
                    })


class ProtoTests(TemporaryTest):
    def setUp(self):
        super().setUp()
        self.project = self.root / "project"
        self.package = self.project / "Proto"
        self.derived = self.root / "derived"
        self.generator = self.derived / "Build/Intermediates.noindex/BuildToolPluginIntermediates/proto.output"
        manifest = []
        for target in ("VPNProto", "MutagenProto"):
            source = self.package / "Sources" / target
            source.mkdir(parents=True)
            (source / "sample.proto").write_text('syntax = "proto3";')
            config = {"generate": {"messages": True, "clients": target == "VPNProto", "servers": False}}
            (source / "grpc-swift-proto-generator-config.json").write_text(json.dumps(config))
            generated = self.generator / target / "GRPCProtobufGenerator"
            generated.mkdir(parents=True)
            (generated / "sample.pb.swift").write_text("// generated")
            if target == "VPNProto":
                (generated / "sample.grpc.swift").write_text("// generated client")
            manifest.append(f'.target(\n            name: "{target}",\n            plugins: [generator]\n        )')
        self.manifest = self.package / "Package.swift"
        self.manifest.write_text("\n".join(manifest))

    def test_check_is_read_only_then_copies_validated_bindings(self):
        original = self.manifest.read_text()
        self.run_script(SCRIPTS / "prepare-codeql-proto.py", [self.project, self.derived, "--check"])
        self.assertEqual(self.manifest.read_text(), original)
        proto.prepare(self.project, self.derived, False)
        self.assertNotIn("plugins: [generator]", self.manifest.read_text())
        generated = self.package / "Sources/VPNProto/GeneratedCodeQL"
        self.assertEqual({path.name for path in generated.iterdir()}, {"sample.pb.swift", "sample.grpc.swift"})

    def test_missing_and_empty_outputs_fail_without_modifying_sources(self):
        output = self.generator / "VPNProto/GRPCProtobufGenerator/sample.pb.swift"
        for content in (None, ""):
            if content is None:
                output.unlink()
            else:
                output.write_text(content)
            with self.assertRaisesRegex(SystemExit, "missing or incomplete"):
                proto.prepare(self.project, self.derived, False)
        self.assertNotIn("GeneratedCodeQL", str(list((self.package / "Sources").rglob("*"))))

    def test_missing_proto_and_misplaced_plugin_rejected(self):
        source = self.package / "Sources/VPNProto/sample.proto"
        source.unlink()
        with self.assertRaisesRegex(SystemExit, "Missing protocol inputs"):
            proto.prepare(self.project, self.derived, True)
        source.write_text("example")
        self.manifest.write_text(self.manifest.read_text().replace("plugins: [generator]", "", 1))
        with self.assertRaisesRegex(SystemExit, "Cannot find the generation plug-in"):
            proto.prepare(self.project, self.derived, False)


class ReplayTests(TemporaryTest):
    def setUp(self):
        super().setUp()
        self.swiftc = self.root / "swiftc"
        self.swiftc.touch()
        self.log = self.root / "build.log"
        self.swift_file = self.root / "Source.swift"
        self.swift_file.touch()
        self.filelist = self.root / "source.SwiftFileList"
        self.filelist.write_text(shlex.quote(str(self.swift_file)))

    def target_log(self, target, args=None):
        project, name = target
        command = args or [str(self.swiftc), "-c", f"@{self.filelist}"]
        return (f"SwiftDriver (in target '{name}' from project '{project}')\n"
                f"    cd {shlex.quote(str(self.root))}\n"
                f"    builtin-SwiftDriver -- {shlex.join(command)}\n")

    def test_records_every_expected_target_and_verifies_inputs(self):
        self.log.write_text("unrelated output\n" + "".join(self.target_log(t) for t in sorted(replay.TARGETS)))
        with patch.object(replay.subprocess, "check_output", return_value=str(self.swiftc)):
            commands = replay.compiler_commands(self.log)
        self.assertEqual(set(commands), replay.TARGETS)
        with patch.object(replay.subprocess, "check_output", return_value=b"Source.swift\0"):
            self.assertEqual(replay.verify_inputs(commands, self.root), 1)

    def test_missing_duplicate_and_wrong_compilers_fail(self):
        target = next(iter(replay.TARGETS))
        valid = self.target_log(target)
        cases = [
            ("SwiftDriver unrelated\n", "Missing compiler commands"),
            (valid + valid, "duplicate"),
            (self.target_log(target, ["wrong-compiler", "-c"]), "Invalid Swift compiler"),
            (self.target_log(target, [str(self.swiftc)]), "Invalid Swift compiler"),
        ]
        for log, message in cases:
            with self.subTest(message=message):
                self.log.write_text(log)
                with patch.object(replay.subprocess, "check_output", return_value=str(self.swiftc)):
                    with self.assertRaisesRegex(SystemExit, message):
                        replay.compiler_commands(self.log)

    def test_input_validation_rejects_missing_and_external_paths(self):
        for cwd, command, message in [
            (self.root.parent, [f"@{self.filelist}"], "outside"),
            (self.root, [], "ambiguous"),
            (self.root, [f"@{self.filelist}"], "missing from compiler"),
        ]:
            with patch.object(replay.subprocess, "check_output", return_value=b"Missing.swift\0"):
                with self.assertRaisesRegex(SystemExit, message):
                    replay.verify_inputs({("project", "target"): (cwd, command)}, self.root)

    def test_replay_removes_incremental_and_batches(self):
        commands = {
            ("project", "first"): (self.root, [str(self.swiftc), "-c", "-incremental", "-j4", "-enable-batch-mode"]),
            ("project", "second"): (self.root, [str(self.swiftc), "-c", "-enable-batch-mode", "-driver-batch-count", "4"]),
            ("project", "third"): (self.root, [str(self.swiftc), "-c"]),
        }
        with patch.object(replay, "compiler_commands", return_value=commands), \
                patch.object(replay, "verify_inputs", return_value=1), \
                patch.object(replay.subprocess, "run") as run:
            for args in ([str(self.log), str(self.root), "--check"], [str(self.log), str(self.root)]):
                with patch.object(sys, "argv", ["replay", *args]):
                    replay.main()
            self.assertEqual(run.call_count, 3)
            first, second, third = [call.args[0] for call in run.call_args_list]
            self.assertIn("-j2", first)
            self.assertNotIn("-incremental", first)
            self.assertEqual(first[-2:], ["-driver-batch-count", "1"])
            self.assertEqual(second[-2:], ["-driver-batch-count", "1"])
            self.assertEqual(third, [str(self.swiftc), "-c"])


class ReleaseRecoveryTests(TemporaryTest):
    source = "a" * 40
    head = "b" * 40

    def responses(self):
        return [
            {"workflow_id": 1, "head_branch": "main", "head_sha": self.source,
             "status": "completed", "event": "workflow_dispatch"},
            {"id": 1},
            {"jobs": [{"name": name, "conclusion": "success"} for name in (
                "build", "ci / test", "ci / fmt", "ci / lint",
                "codeql / Analyze (swift)", "codeql / Analyze (actions)") ]},
            {"artifacts": [{"name": "unsigned-fork", "expired": False}]},
        ]

    def recover(self, responses, returncodes=(0, 0)):
        with patch.object(plan, "command", side_effect=map(json.dumps, responses)), \
                patch.object(plan.subprocess, "run", side_effect=[Mock(returncode=c) for c in returncodes]):
            return plan.recovery_commit("123", self.head)

    def test_valid_archive_and_rejected_recoveries(self):
        self.assertEqual(self.recover(self.responses()), self.source)
        with self.assertRaisesRegex(ValueError, "numeric"):
            plan.recovery_commit("12x", self.head)
        responses = self.responses()
        responses[0]["head_branch"] = "feature"
        with self.assertRaisesRegex(ValueError, "completed fork release workflow"):
            self.recover(responses)
        for returncodes, message in [((1,), "main history"), ((0, 1), "build inputs changed")]:
            with self.assertRaisesRegex(ValueError, message):
                self.recover(self.responses(), returncodes)
        responses = self.responses()
        responses[2]["jobs"] = [job for job in responses[2]["jobs"] if job["name"] != "build"]
        with self.assertRaisesRegex(ValueError, "lacks successful build"):
            self.recover(responses)
        responses = self.responses()
        responses[3]["artifacts"][0]["expired"] = True
        with self.assertRaisesRegex(ValueError, "no unique retained"):
            self.recover(responses)

    def test_plan_writes_version_and_waits_for_upstream(self):
        output = self.root / "output"
        output.touch()
        upstream = [{"tag_name": "v0.8.6", "draft": False, "prerelease": False}]
        with patch.dict(os.environ, {"RELEASE_MODE": "automatic", "GITHUB_OUTPUT": str(output), "RECOVERY_RUN_ID": ""}), \
                patch.object(plan, "releases", side_effect=[[], upstream]), \
                patch.object(plan, "command", side_effect=["", self.head, self.source]), \
                patch.object(plan.subprocess, "run", return_value=Mock(returncode=0)):
            plan.main()
        values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertEqual(values["tag"], "v0.8.6-rev.1")
        self.assertEqual(values["build"], "0.8.6.30001")
        self.assertEqual(values["commit"], self.head)
        self.assertEqual(values["archive_commit"], self.head)
        with patch.dict(os.environ, {"RELEASE_MODE": "automatic", "GITHUB_OUTPUT": str(output), "RECOVERY_RUN_ID": ""}), \
                patch.object(plan, "releases", side_effect=[[], upstream]), \
                patch.object(plan, "command", side_effect=["", self.head, self.source]), \
                patch.object(plan.subprocess, "run", return_value=Mock(returncode=1)):
            plan.main()

    def test_recovery_validates_and_targets_the_packaging_commit(self):
        output = self.root / "recovery-output"
        upstream = [{"tag_name": "v0.8.6", "draft": False, "prerelease": False}]
        with patch.dict(os.environ, {"RELEASE_MODE": "revision", "GITHUB_OUTPUT": str(output), "RECOVERY_RUN_ID": "123"}), \
                patch.object(plan, "releases", side_effect=[[], upstream]), \
                patch.object(plan, "command", side_effect=["", self.head, self.source]), \
                patch.object(plan, "recovery_commit", return_value=self.source), \
                patch.object(plan.subprocess, "run", return_value=Mock(returncode=0)):
            plan.main()
        values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertEqual(values["commit"], self.head)
        self.assertEqual(values["archive_commit"], self.source)
        self.assertEqual(values["recovery_run"], "123")

    def test_upstream_releases_api_is_paginated(self):
        with patch.object(plan, "command", return_value='[[{"tag_name":"v0.8.6"}],[{"tag_name":"v0.8.7"}]]'):
            self.assertEqual([r["tag_name"] for r in plan.releases("test/repo")], ["v0.8.6", "v0.8.7"])
        with self.assertRaisesRegex(ValueError, "No stable upstream"):
            plan.choose([], [], set(), False)


class ReleaseValidationTests(unittest.TestCase):
    commit = "a" * 40

    def test_latest_run_matches_exact_commit(self):
        runs = {"workflow_runs": [{"id": 4}, {"id": 5}]}
        with patch.object(validate, "command", return_value=json.dumps(runs)) as command:
            self.assertEqual(validate.latest_run("ci.yml", self.commit), {"id": 5})
            self.assertIn(f"head_sha={self.commit}", command.call_args.args[-1])
        with patch.object(validate, "command", return_value='{"workflow_runs": []}'):
            self.assertIsNone(validate.latest_run("ci.yml", self.commit))

    def test_requires_success_of_each_job(self):
        run = {"id": 5, "html_url": "https://example.com", "status": "in_progress"}
        self.assertFalse(validate.check_run("ci.yml", run))
        run.update(status="completed", conclusion="failure")
        with self.assertRaisesRegex(ValueError, "did not pass"):
            validate.check_run("ci.yml", run)
        run["conclusion"] = "success"
        jobs = [{"name": name, "conclusion": "success"} for name in validate.WORKFLOWS["ci.yml"]]
        with patch.object(validate, "command", return_value=json.dumps([{"jobs": jobs}])):
            self.assertTrue(validate.check_run("ci.yml", run))
        jobs[0]["conclusion"] = "skipped"
        with patch.object(validate, "command", return_value=json.dumps([{"jobs": jobs}])):
            with self.assertRaisesRegex(ValueError, "every required job"):
                validate.check_run("ci.yml", run)

    def test_go_codeql_and_new_jobs_must_pass(self):
        workflow = "codeql-fork.yml"
        run = {"id": 8, "status": "completed", "conclusion": "success", "html_url": "https://example.com"}
        jobs = [{"name": name, "conclusion": "success"} for name in ("Analyze (swift)", "Analyze (actions)")]
        for extra in ([], [{"name": "Analyze (go)", "conclusion": "skipped"}],
                      [{"name": "Analyze (go)", "conclusion": "success"}, {"name": "new", "conclusion": "neutral"}]):
            with patch.object(validate, "command", return_value=json.dumps([{"jobs": jobs}, {"jobs": extra}])):
                with self.assertRaisesRegex(ValueError, "every required job"):
                    validate.check_run(workflow, run)

    def test_commit_checks_include_external_checks_and_legacy_statuses(self):
        release = {"check_suite_id": 1}
        check = {"app": {"id": 7}, "name": "review", "check_suite": {"id": 2},
                 "id": 3, "status": "completed", "conclusion": "success"}
        publish = dict(check, check_suite={"id": 1}, status="in_progress", conclusion=None)
        with patch.object(validate, "paged", side_effect=[[release], [publish, check], []]):
            validate.check_commit(self.commit)
        for conclusion in ("failure", "skipped", "neutral", "cancelled", "timed_out", None):
            newer = dict(check, id=4, conclusion=conclusion, status="completed" if conclusion else "queued")
            with patch.object(validate, "paged", side_effect=[[release], [newer, check], []]):
                with self.assertRaisesRegex(ValueError, "review"):
                    validate.check_commit(self.commit)
        with patch.object(validate, "paged", side_effect=[[], [check], [{"context": "external", "state": "pending"}]]):
            with self.assertRaisesRegex(ValueError, "external"):
                validate.check_commit(self.commit)
        with patch.object(validate, "paged", side_effect=[[release], [publish]]):
            with self.assertRaisesRegex(ValueError, "No checks"):
                validate.check_commit(self.commit)

    def test_final_gate_never_dispatches_or_waits_for_missing_or_running_checks(self):
        with patch.object(validate, "dispatch_missing") as dispatch, patch.object(validate.time, "sleep") as sleep:
            for run in (None, {"status": "in_progress"}):
                with patch.object(validate, "latest_run", return_value=run):
                    with self.assertRaises(ValueError):
                        validate.validate(self.commit, final=True)
            dispatch.assert_not_called()
            sleep.assert_not_called()

    def test_final_gate_rechecks_both_commits_and_propagates_failure(self):
        archive = "b" * 40
        env = {"RELEASE_COMMIT": self.commit, "ARCHIVE_COMMIT": archive, "FINAL_CHECK": "true"}
        with patch.dict(os.environ, env), patch.object(validate, "latest_run", return_value={"id": 7}), \
                patch.object(validate, "check_run", return_value=True), \
                patch.object(validate, "check_commit", side_effect=[None, ValueError("blocked")]) as checked:
            with self.assertRaisesRegex(ValueError, "blocked"):
                validate.main()
            self.assertEqual([call.args[0] for call in checked.call_args_list], [self.commit, archive])

    def test_missing_workflow_dispatch_requires_current_main(self):
        with patch.object(validate, "command", side_effect=[json.dumps({"object": {"sha": self.commit}}), ""]) as command:
            validate.dispatch_missing("ci.yml", self.commit)
            self.assertEqual(command.call_args.args[:4], ("gh", "workflow", "run", "ci.yml"))
        with patch.object(validate, "command", return_value=json.dumps({"object": {"sha": "b" * 40}})):
            with self.assertRaisesRegex(ValueError, "archived release commit"):
                validate.dispatch_missing("ci.yml", self.commit)

    def test_waits_for_missing_and_running_workflows(self):
        with patch.object(validate, "WORKFLOWS", {"ci.yml": {"test"}}), \
                patch.object(validate, "latest_run", side_effect=[None, None, {"id": 5}, {"id": 5}]), \
                patch.object(validate, "dispatch_missing") as dispatch, \
                patch.object(validate, "check_run", side_effect=[False, True]), \
                patch.object(validate, "check_commit") as check_commit, \
                patch.object(validate.time, "sleep"):
            validate.validate(self.commit)
            check_commit.assert_called_once_with(self.commit)
            dispatch.assert_called_once_with("ci.yml", self.commit)

    def test_timeout_and_invalid_commit(self):
        with self.assertRaisesRegex(ValueError, "Invalid release commit"):
            validate.validate("invalid")
        with patch.object(validate, "WORKFLOWS", {"ci.yml": {"test"}}), \
                patch.object(validate, "latest_run", return_value={"id": 5}), \
                patch.object(validate, "check_run", return_value=False), \
                patch.object(validate.time, "monotonic", side_effect=[0, 3601]):
            with self.assertRaisesRegex(TimeoutError, "still pending"):
                validate.validate(self.commit)


class ReleaseReplacementTests(unittest.TestCase):
    def test_replacement_requires_existing_revision_one(self):
        upstream = [{"tag_name": "v0.8.6", "draft": False, "prerelease": False}]
        fork = [{"tag_name": "v0.8.6-rev.1", "draft": False}]
        self.assertEqual(plan.choose_replacement(upstream, fork, "v0.8.6-rev.1"), ("v0.8.6", 1, "v0.8.6-rev.1"))
        with self.assertRaisesRegex(ValueError, "revision 1"):
            plan.choose_replacement(upstream, fork, "v0.8.6-rev.2")
        for parents, releases in [([], fork), (upstream, [])]:
            with self.assertRaisesRegex(ValueError, "published revision"):
                plan.choose_replacement(parents, releases, "v0.8.6-rev.1")

    def test_replacement_preserves_existing_tag_until_publication(self):
        tag = "v0.8.6-rev.1"
        current = "a" * 40
        previous = "b" * 40
        with patch.object(plan, "command", return_value=previous) as command:
            plan.verify_release_target([], {tag}, tag, current, True)
            command.assert_not_called()
            with self.assertRaisesRegex(ValueError, "targets a different commit"):
                plan.verify_release_target([], {tag}, tag, current, False)
        draft = {"tag_name": tag, "draft": True, "target_commitish": previous}
        with self.assertRaisesRegex(ValueError, "Draft"):
            plan.verify_release_target([draft], set(), tag, current, True)


def load_tests(loader, tests, pattern):
    tests.addTests(loader.loadTestsFromModule(test_plan))
    return tests


if __name__ == "__main__":
    unittest.main()
