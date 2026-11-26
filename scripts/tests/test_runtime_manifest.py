from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[2] / "VoiceHub" / "build" / "verify_runtime_manifest.py"


class RuntimeManifestTests(unittest.TestCase):
    def run_manifest(self, action: str, root: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), action, str(root)],
            check=False,
            capture_output=True,
            text=True,
        )

    def test_manifest_covers_every_regular_file_and_detects_mutation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "bin").mkdir()
            (root / "lib").mkdir()
            (root / "bin" / "whisper-real").write_bytes(b"binary")
            (root / "lib" / "libwhisper.dylib").write_bytes(b"library")
            (root / "include" / "mimalloc").mkdir(parents=True)
            (root / "include" / "mimalloc.h").write_bytes(b"parent-file")
            (root / "include" / "mimalloc" / "types.h").write_bytes(b"nested-file")
            (root / "SOURCE-COMMIT").write_text("pinned\n", encoding="utf-8")
            (root / "BUILD-CONFIG").write_text("release\n", encoding="utf-8")

            self.assertEqual(self.run_manifest("write", root).returncode, 0)
            manifest = (root / "SHA256SUMS").read_text(encoding="utf-8")
            self.assertIn("  bin/whisper-real\n", manifest)
            self.assertIn("  lib/libwhisper.dylib\n", manifest)
            paths = [line.split("  ", 1)[1] for line in manifest.splitlines()]
            self.assertEqual(paths, sorted(paths))
            self.assertEqual(self.run_manifest("verify", root).returncode, 0)

            (root / "bin" / "whisper-real").write_bytes(b"modified")
            failed = self.run_manifest("verify", root)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("checksum mismatch", failed.stderr)

    def test_manifest_rejects_unlisted_files_and_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "runtime").write_bytes(b"runtime")
            self.assertEqual(self.run_manifest("write", root).returncode, 0)
            (root / "unexpected").write_bytes(b"extra")
            self.assertNotEqual(self.run_manifest("verify", root).returncode, 0)
            (root / "unexpected").unlink()
            (root / "link").symlink_to("runtime")
            self.assertNotEqual(self.run_manifest("verify", root).returncode, 0)

    def test_materialize_replaces_only_internal_file_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = root / "python3.13"
            target.write_bytes(b"runtime")
            link = root / "python3"
            link.symlink_to("python3.13")
            result = self.run_manifest("materialize", root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(link.is_symlink())
            self.assertEqual(link.read_bytes(), b"runtime")
            self.assertEqual(self.run_manifest("write", root).returncode, 0)
            self.assertEqual(self.run_manifest("verify", root).returncode, 0)

            outside = root.parent / "outside-runtime-fixture"
            outside.write_bytes(b"outside")
            try:
                escaping = root / "escaping"
                escaping.symlink_to(outside)
                failed = self.run_manifest("materialize", root)
                self.assertNotEqual(failed.returncode, 0)
            finally:
                outside.unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
