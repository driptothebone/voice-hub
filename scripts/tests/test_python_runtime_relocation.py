from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[2] / "VoiceHub" / "build" / "relocate_python_runtime.py"


class PythonRuntimeRelocationTests(unittest.TestCase):
    def test_removes_generated_paths_and_rewrites_sysconfig_dynamically(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "python"
            binary_dir = root / "bin"
            library_dir = root / "lib" / "python3.13"
            cache = library_dir / "__pycache__"
            binary_dir.mkdir(parents=True)
            cache.mkdir(parents=True)
            (binary_dir / "python3.13").write_bytes(b"python")
            (binary_dir / "python3").symlink_to("python3.13")
            (binary_dir / "unneeded-tool").write_text(
                "#!/private/build/python/bin/python3\n", encoding="utf-8"
            )
            (cache / "module.pyc").write_bytes(b"/private/build/python")
            sysconfig = library_dir / "_sysconfigdata__darwin_darwin.py"
            sysconfig.write_text(
                'build_time_vars = {"BINDIR": "/private/build/python/bin"}\n',
                encoding="utf-8",
            )

            result = subprocess.run(
                [sys.executable, str(SCRIPT), str(root), "/private/build/python"],
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((binary_dir / "unneeded-tool").exists())
            self.assertFalse(cache.exists())
            text = sysconfig.read_text(encoding="utf-8")
            self.assertNotIn("/private/build/python", text)

            spec = importlib.util.spec_from_file_location("fixture_sysconfig", sysconfig)
            assert spec and spec.loader
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            self.assertEqual(module.build_time_vars["BINDIR"], str(root.resolve() / "bin"))


if __name__ == "__main__":
    unittest.main()
