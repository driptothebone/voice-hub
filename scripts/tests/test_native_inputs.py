"""Small offline fixtures: no native compilation, dependency install or model access."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("native_inputs", ROOT / "scripts/native_inputs.py")
assert SPEC and SPEC.loader
NATIVE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(NATIVE)


class NativeInputTests(unittest.TestCase):
    def test_plan_has_four_explicit_project_managed_inputs_and_pinned_builders(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = (Path(temporary) / "checkout with spaces").resolve()
            plan = NATIVE.plan(root)
            env = plan["environment"]
            config = json.loads((ROOT / "scripts/bounded-build.json").read_text())
            expected_keys = {item.removeprefix("{env:").removesuffix("}") for item in config["inputs"]}
            self.assertEqual(set(NATIVE.INPUTS), expected_keys)
            for key, name in NATIVE.INPUTS.items():
                self.assertEqual(Path(env[key]), root / "build/native-inputs" / name)
            self.assertEqual([cmd[1] for cmd in plan["commands"]], [
                "scripts/build-lgpl-ffmpeg.sh", "scripts/build-whisper-macos.sh",
                "scripts/build-libsndfile-macos.sh", "scripts/fetch-corresponding-source.sh"])
            self.assertEqual(plan["commands"][0][2], str(root / "build/native-work/ffmpeg"))
            self.assertEqual(plan["commands"][-1][2], env["VOICEHUB_CORRESPONDING_SOURCE"])
            self.assertEqual(env["VOICEHUB_MACOS_DEPLOYMENT_TARGET"], "14.0")
            self.assertEqual(Path(env["VOICEHUB_WHISPER_BUILD_ROOT"]), root / "build/native-work/whisper")
            self.assertEqual(Path(env["VOICEHUB_SNDFILE_BUILD_ROOT"]), root / "build/native-work/libsndfile")
            self.assertFalse(root.exists(), "planning is read-only")
            self.assertFalse(any("MODEL" in key or "SIGN" in key or "KEYCHAIN" in key for key in env))

    def test_current_fetch_manifest_keeps_both_piper_sources(self):
        archives = NATIVE.source_archives(ROOT / "scripts/fetch-corresponding-source.sh")
        self.assertEqual(len(archives), 8)
        self.assertIn("piper_tts-1.8.0.tar.gz", archives)
        self.assertIn("espeak-ng-724808c5a83f9ef95fdd0db886ba7ba537ff224a.tar.gz", archives)

    def test_missing_complete_and_corrupt_synthetic_inputs(self):
        with tempfile.TemporaryDirectory() as temporary:
            env = NATIVE.plan(Path(temporary))["environment"]
            payload = b"synthetic upstream source"
            archives = {"piper_tts-1.8.0.tar.gz": hashlib.sha256(payload).hexdigest()}
            missing = NATIVE.check_paths(env, archives)
            self.assertTrue(any("bin/whisper-real" in issue for issue in missing))
            self.assertTrue(any("piper_tts-1.8.0.tar.gz" in issue for issue in missing))
            for key, names in NATIVE.RUNTIME_PATHS.items():
                for name in names:
                    path = Path(env[key]) / name
                    if name == "lib":
                        path.mkdir(parents=True)
                    else:
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_bytes(b"synthetic presence marker, not a native runtime")
            source = Path(env["VOICEHUB_CORRESPONDING_SOURCE"])
            (source / "build-material").mkdir(parents=True)
            for name in ("SHA256SUMS", "BUILD-MATERIAL-SHA256SUMS", "build-material/README.md"):
                (source / name).write_text("synthetic marker")
            archive = source / next(iter(archives))
            archive.write_bytes(payload)
            self.assertEqual(NATIVE.check_paths(env, archives), [])
            archive.write_bytes(b"corrupt")
            self.assertIn("SHA-256 mismatch", NATIVE.check_paths(env, archives)[0])
            archive.unlink()
            self.assertTrue(any("missing:" in issue for issue in NATIVE.check_paths(env, archives)))

    def test_printed_recipe_is_shell_syntax_and_json_is_read_only(self):
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([sys.executable, str(ROOT / "scripts/native_inputs.py")],
                                capture_output=True, text=True, check=True, env=env)
        subprocess.run(["bash", "-n"], input=result.stdout, text=True, check=True)
        result = subprocess.run([sys.executable, str(ROOT / "scripts/native_inputs.py"), "--json"],
                                capture_output=True, text=True, check=True, env=env)
        self.assertEqual(json.loads(result.stdout), NATIVE.plan(ROOT))

    def test_manifest_parser_fails_closed_on_unpinned_or_unsafe_entries(self):
        with tempfile.TemporaryDirectory() as temporary:
            recipe = Path(temporary) / "fetch.sh"
            for text in ("# empty", 'fetch "name" "https://example.invalid/source" "x.tar.gz" "bad"',
                         'fetch n https://example.invalid/x ../x ' + "a" * 64):
                recipe.write_text(text)
                with self.assertRaises(ValueError):
                    NATIVE.source_archives(recipe)


if __name__ == "__main__":
    unittest.main()
