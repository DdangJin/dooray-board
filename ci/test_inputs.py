import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

import inputs


class GitPolicyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        original = os.getcwd()
        os.chdir(self.temp.name)
        self.addCleanup(os.chdir, original)
        self.git("init", "-q")
        self.git("config", "user.name", "Policy fixture")
        self.git("config", "user.email", "policy@example.invalid")
        self.git("config", "core.hooksPath", "/dev/null")
        for path in inputs.REQUIRED | {
            f"{folder}/Fixture.swift" for folder in inputs.TARGET_DIRS
        } | {"docs/DEVELOPMENT.md", "ci/inputs.py", "Tests/DoorayBoardCoreTests/raw \nname.swift"}:
            self.write(path, b"original\n")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", *args], stderr=subprocess.PIPE).decode("ascii").strip()

    def write(self, path, data):
        target = Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def modified(self, path):
        self.write(path, b"edited\n")
        return self.commit()

    def test_swift_transitive_units_and_raw_paths(self):
        cases = {
            "Sources/DoorayBoardCore/Fixture.swift": {"core", "adapters", "ui", "cli"},
            "Sources/DoorayBoardAdapters/Fixture.swift": {"adapters", "ui"},
            "Sources/DoorayBoardUI/Fixture.swift": {"adapters", "ui"},
            "Sources/DoorayBoard/Fixture.swift": {"adapters", "ui"},
            "Sources/DoorayBoardScreenshots/Fixture.swift": {"adapters"},
            "Tests/DoorayBoardCoreTests/raw \nname.swift": {"core"},
            "Tests/Fixtures/UpdateBundleSwapFixture.swift": {"adapters", "bundle"},
            "Sources/DoorayBoard/AppDelegate+Actions.swift": {"adapters", "ui", "voiceover"},
        }
        original = inputs.snapshot(self.base)
        for path, units in cases.items():
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", self.base)
                head = self.modified(path)
                package = path.startswith("Sources/")
                self.assertEqual(inputs.changes(self.base, head), (units, package, False))
                current = inputs.snapshot(head)
                self.assertEqual({key for key in current if current[key] != original[key]},
                                 units | ({"package"} if package else set()))

    def test_every_lifecycle_unit_has_an_independent_input(self):
        paths = {
            "launch": "install-launchagent.sh",
            "bundle": "test-lifecycle-build.sh",
            "scanner": "Tests/test-signing-setup-race.sh",
            "cli": "Tests/test-cli-diagnostics.sh",
            "version": "README.md",
            "dmg": "package-dmg.sh",
            "sign": "signing-identity.sh",
            "publish": "bump-version.sh",
            "updater": "Tests/Fixtures/test-updater-bundle-version.sh",
            "voiceover": "Tests/test-voiceover-focus.sh",
        }
        before = inputs.snapshot(self.base)
        parent = self.base
        for unit, path in paths.items():
            with self.subTest(unit=unit):
                head = self.modified(path)
                after = inputs.snapshot(head)
                self.assertIn(unit, inputs.changes(parent, head)[0])
                self.assertNotEqual(before[unit], after[unit])
                before, parent = after, head

    def test_readme_is_version_input_but_other_docs_are_not(self):
        docs = self.modified("docs/DEVELOPMENT.md")
        self.assertEqual(inputs.changes(self.base, docs), (set(), False, True))
        self.assertEqual(inputs.snapshot(self.base), inputs.snapshot(docs))
        readme = self.modified("README.md")
        self.assertEqual(inputs.changes(docs, readme), ({"version"}, False, False))
        self.assertEqual(inputs.changes(self.base, readme), ({"version"}, False, False))
        self.assertEqual(inputs.changes(readme, readme), (set(), False, False))

    def test_common_and_unknown_inputs_require_full_validation(self):
        for path in ("check-docs.sh", "ci/inputs.py", "Sources/DoorayBoardCore/unknown.txt", "unexpected.sh.extra"):
            with self.subTest(path=path):
                head = self.modified(path)
                self.assertEqual(inputs.changes(self.base, head), (set(inputs.UNITS), True, False))
                self.assertNotEqual(inputs.snapshot(self.base)["policy"], inputs.snapshot(head)["policy"])

    def test_added_removed_and_renamed_executable_inputs_invalidate_policy_decision(self):
        new = "Tests/DoorayBoardCoreTests/new fixture.swift"
        original = Path("Tests/DoorayBoardCoreTests/Fixture.swift")
        self.write(new, b"new\n")
        added = self.commit()
        original.unlink()
        removed = self.commit()
        Path(new).rename(original)
        renamed = self.commit()
        for old, new in ((self.base, added), (added, removed), (removed, renamed)):
            self.assertEqual(inputs.changes(old, new), (set(inputs.UNITS), True, False))

    def test_unsupported_mode_and_missing_required_input(self):
        path = Path("docs/DEVELOPMENT.md")
        path.chmod(0o755)
        mode = self.commit()
        self.assertEqual(inputs.changes(self.base, mode), (set(inputs.UNITS), True, False))
        path.unlink()
        path.symlink_to("../README.md")
        symlink = self.commit()
        self.assertEqual(inputs.changes(mode, symlink), (set(inputs.UNITS), True, False))
        Path("Tests/Fixtures/UpdateBundleSwapFixture.swift").unlink()
        missing = self.commit()
        for check in (lambda: inputs.changes(symlink, missing), lambda: inputs.snapshot(missing)):
            with self.assertRaisesRegex(inputs.PolicyError, "UpdateBundleSwapFixture"):
                check()

    def test_pr_uses_the_checked_out_merge_tree(self):
        self.git("checkout", "-qb", "topic")
        pr_head = self.modified("Tests/DoorayBoardUITests/Fixture.swift")
        self.git("checkout", "-qb", "base-branch", self.base)
        base = self.modified("Sources/DoorayBoardCore/Fixture.swift")
        self.git("merge", "--no-edit", pr_head)
        merge_sha = self.git("rev-parse", "HEAD")
        self.assertEqual(inputs.changes(base, merge_sha), ({"ui"}, False, False))
        self.assertEqual(inputs.changes(base, pr_head), (set(inputs.UNITS), True, False))
        self.assertEqual(inputs.changes(self.base, merge_sha), ({"core", "adapters", "ui", "cli"}, True, False))

    def test_replay_does_not_jump_over_failed_or_unknown_history(self):
        readme = self.modified("README.md")
        docs = self.modified("docs/DEVELOPMENT.md")
        def row(sha, conclusion):
            return {"head_sha": sha, "conclusion": conclusion}
        replay = inputs.replay([row(docs, "success"), row(readme, "failure"), row(self.base, "success")])
        self.assertEqual(replay["full_count"], 2)
        newest, failed, oldest = replay["pushes"]
        self.assertEqual(set(newest["run"]), set(inputs.UNITS))
        self.assertEqual(failed["run"], ["version"])
        self.assertEqual(failed["conclusion"], "failure")
        self.assertEqual(set(oldest["run"]), set(inputs.UNITS))
        missing = "1234" * 10
        self.assertEqual(inputs.changes(missing, docs), (set(inputs.UNITS), True, False))

    def test_image_links_must_use_tracked_relative_paths(self):
        self.write("docs/images/board view.png", png())
        self.write("README.md", b'<img src="docs/images/board%20view.png?size=2">\n')
        self.write("docs/DEVELOPMENT.md", b"![ok](<images/board view.png>)\n![external](https://example.com/logo.png)\n")
        self.commit()
        inputs.check_docs()
        self.write("docs/images/lost.png", png())
        for text in (b"[diagram][fig]\n\n[fig]: images/lost.png\n", b"![diagram](images/no-extension)\n"):
            self.write("docs/DEVELOPMENT.md", text)
            with self.assertRaisesRegex(inputs.PolicyError, "Missing tracked relative image"):
                inputs.check_docs()


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(width=1):
    ihdr = chunk(b"IHDR", struct.pack(">IIBBBBB", width, 1, 8, 2, 0, 0, 0))
    return inputs.PNG_SIGNATURE + ihdr + chunk(b"IDAT", zlib.compress(b"\0\0\0\0")) + chunk(b"IEND", b"")


class PngTests(unittest.TestCase):
    def test_png_rejects_bad_signature_dimensions_crc_length_and_end(self):
        data = png()
        inputs._check_png(io.BytesIO(data))
        for invalid in (b"JPEG" + data[4:], png(width=0), data[:-1] + b"X", data[:-12],
                        data[:8] + b"\x7f\xff\xff\xff" + data[12:], data + b"X"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                inputs._check_png(io.BytesIO(invalid))


@unittest.skipUnless(sys.platform == 'darwin', 'SwiftPM graph is checked on macOS')
class GraphTests(unittest.TestCase):
    def test_unsharded_manifest_has_expected_graph(self):
        with patch.dict(os.environ, {"DOORAY_BOARD_TEST_SHARD": "unexpected-fixture"}):
            inputs.check_graph()

    def test_missing_dependency_fails_closed(self):
        # This changed graph is syntactically valid but must never enable selection.
        env = os.environ.copy()
        env.pop("DOORAY_BOARD_TEST_SHARD", None)
        dump = json.loads(inputs._command("swift", "package", "dump-package", env=env))
        adapter_tests = next(target for target in dump["targets"] if target["name"] == "DoorayBoardAdaptersTests")
        adapter_tests["dependencies"].pop()
        with patch.object(inputs, "_command", return_value=json.dumps(dump).encode()):
            with self.assertRaisesRegex(inputs.PolicyError, "graph or input layout changed"):
                inputs.check_graph()


if __name__ == "__main__":
    unittest.main()
