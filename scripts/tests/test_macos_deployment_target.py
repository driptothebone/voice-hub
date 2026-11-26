"""Regression tests for the release's fail-closed Mach-O deployment gate."""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location(
    "deployment_gate", ROOT / "VoiceHub/build/verify_macos_deployment_target.py")
assert spec is not None and spec.loader is not None
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
MACOS = "cmd LC_BUILD_VERSION\n platform MACOS\n minos 14.0\n sdk 26.0\n"


class DeploymentGateTests(unittest.TestCase):
    def test_modern_and_legacy_macos_targets(self):
        self.assertEqual(gate.parse_target(MACOS), "14.0")
        self.assertEqual(gate.parse_target(
            "cmd LC_VERSION_MIN_MACOSX\n version 10.13\n sdk 12.0\n"), "10.13")

    def test_rejects_non_macos_missing_and_ambiguous_targets(self):
        for output in [MACOS.replace("MACOS", "IOS"), "", MACOS + MACOS,
                       MACOS.replace("14.0", "invalid")]:
            with self.subTest(output=output), self.assertRaises((RuntimeError, ValueError)):
                gate.parse_target(output)

    def test_thin_input_does_not_attempt_extraction(self):
        with patch.object(gate, "run", return_value=MACOS) as run:
            self.assertEqual(gate.target_for_slice(Path("thin"), "arm64", ["arm64"]), "14.0")
            run.assert_called_once_with("xcrun", "vtool", "-show-build", "thin")

    def test_failed_universal_extraction_never_falls_back(self):
        with patch.object(gate, "run", side_effect=subprocess.CalledProcessError(1, "lipo")) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                gate.target_for_slice(Path("fat"), "x86_64", ["arm64", "x86_64"])
            self.assertEqual(run.call_count, 1)

    def test_every_universal_slice_is_checked(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "fat").write_bytes(b"\xca\xfe\xba\xbe")
            with patch.object(gate, "slices", return_value=["arm64", "x86_64"]), patch.object(
                    gate, "target_for_slice", side_effect=["14.0", "26.0"]) as target:
                count, failures = gate.audit(root, "14.0")
            self.assertEqual(count, 2)
            self.assertEqual(target.call_count, 2)
            self.assertEqual(len(failures), 1)
            self.assertIn("x86_64 minos 26.0", failures[0])

    def test_unreadable_files_and_broken_links_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file = root / "unreadable"
            file.write_bytes(b"\xcf\xfa\xed\xfe")
            with patch.object(Path, "open", side_effect=PermissionError("denied")):
                _, failures = gate.audit(root, "14.0")
            self.assertTrue(any("denied" in failure for failure in failures))
            (root / "broken").symlink_to(root / "missing")
            with self.assertRaises(RuntimeError):
                gate.is_macho(root / "broken")

    def test_empty_inventory_and_lipo_failure_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertTrue(gate.audit(root, "14.0")[1])
            (root / "bad").write_bytes(b"\xcf\xfa\xed\xfe")
            with patch.object(gate, "slices", side_effect=RuntimeError("no slices")):
                self.assertTrue(gate.audit(root, "14.0")[1])


if __name__ == "__main__":
    unittest.main()
