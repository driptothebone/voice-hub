from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
MODULE_PATH = ROOT / "scripts/model_bootstrap.py"
SPEC = importlib.util.spec_from_file_location("model_bootstrap", MODULE_PATH)
assert SPEC and SPEC.loader
BOOTSTRAP = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BOOTSTRAP)


class FakeResponse(io.BytesIO):
    def __init__(self, payload: bytes, url: str = "https://example.invalid/asset"):
        super().__init__(payload)
        self.url = url

    def geturl(self) -> str:
        return self.url

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        self.close()


class InterruptedResponse(FakeResponse):
    def __init__(self, payload: bytes):
        super().__init__(payload)
        self.reads = 0

    def read(self, size: int | None = -1) -> bytes:
        self.reads += 1
        if self.reads == 1:
            return super().read(2)
        raise OSError("synthetic interrupted transfer")


class ModelBootstrapTests(unittest.TestCase):
    def asset(self, payload: bytes, identifier: str = "whisper-test") -> dict:
        return {
            "id": identifier,
            "install": f"whisper/{identifier}.bin",
            "url": "https://example.invalid/asset",
            "bytes": len(payload),
            "sha256": hashlib.sha256(payload).hexdigest(),
        }

    def test_selectors_are_exact_and_piper_is_never_selected(self) -> None:
        manifest = {"assets": [
            {"id": "whisper-large-v3"},
            {"id": "kokoro-model"},
            {"id": "piper-voice"},
        ]}
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "stt")], ["whisper-large-v3"])
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "tts-assets")], ["kokoro-model"])
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "all")], ["whisper-large-v3", "kokoro-model"])

    def test_group_selectors_skip_optional_assets(self) -> None:
        manifest = {"assets": [
            {"id": "whisper-large-v3", "default": True},
            {"id": "whisper-large-v3-turbo", "default": False},
            {"id": "kokoro-model", "default": True},
        ]}
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "stt")], ["whisper-large-v3"])
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "all")],
                         ["whisper-large-v3", "kokoro-model"])

    def test_asset_ids_are_exact_ordered_once_and_allow_optional(self) -> None:
        manifest = {"assets": [
            {"id": "whisper-large-v3", "default": True},
            {"id": "whisper-large-v3-turbo", "default": False},
            {"id": "kokoro-model", "default": True},
        ]}
        selected = BOOTSTRAP.select_asset_ids(
            manifest, ["whisper-large-v3-turbo", "kokoro-model", "whisper-large-v3-turbo"])
        self.assertEqual([a["id"] for a in selected], ["whisper-large-v3-turbo", "kokoro-model"])
        with self.assertRaises(KeyError) as raised:
            BOOTSTRAP.select_asset_ids(manifest, ["whisper-large", "whisper-large-v3", "turbo"])
        self.assertEqual(raised.exception.args[0], "whisper-large, turbo")

    def test_shipped_manifest_pins_turbo_as_an_optional_asset(self) -> None:
        manifest = json.loads((ROOT / "scripts/model-manifest.json").read_text(encoding="utf-8"))
        assets = {asset["id"]: asset for asset in manifest["assets"]}
        turbo = assets["whisper-large-v3-turbo"]
        self.assertEqual(turbo["install"], "whisper/ggml-large-v3-turbo.bin")
        self.assertEqual(turbo["url"],
                         "https://huggingface.co/ggerganov/whisper.cpp/resolve/"
                         "5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo.bin")
        self.assertEqual(turbo["bytes"], 1624555275)
        self.assertEqual(turbo["sha256"], "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69")
        self.assertIs(turbo["default"], False)
        self.assertIs(turbo["required"], False)
        # large-v3 stays the only default Whisper model.
        self.assertEqual([a["id"] for a in BOOTSTRAP.select_assets(manifest, "stt")], ["whisper-large-v3"])
        self.assertNotIn("whisper-large-v3-turbo", [a["id"] for a in BOOTSTRAP.select_assets(manifest, "all")])

    def run_bootstrap(self, arguments: list[str], manifest: Path, models: Path) -> subprocess.CompletedProcess:
        return subprocess.run(
            [str(ROOT / "scripts/bootstrap-models.sh"), *arguments],
            env=os.environ | {"VOICEHUB_MODELS_ROOT": str(models), "VOICEHUB_MODEL_MANIFEST": str(manifest)},
            text=True, capture_output=True,
        )

    def test_asset_flag_plans_exact_ids_and_rejects_unknown_or_mixed_selection(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            models = base / "absent-models"
            manifest = base / "manifest.json"
            default = self.asset(b"default", "whisper-default")
            optional = self.asset(b"optional", "whisper-optional") | {"default": False}
            manifest.write_text(json.dumps({"schema": 1, "assets": [default, optional]}), encoding="utf-8")

            planned = self.run_bootstrap(["--asset", "whisper-optional", "--plan"], manifest, models)
            self.assertEqual(planned.returncode, 0, planned.stderr)
            self.assertIn("whisper-optional:", planned.stdout)
            self.assertNotIn("whisper-default:", planned.stdout)
            self.assertIn("Selected --asset whisper-optional:", planned.stdout)
            self.assertFalse(models.exists())

            both = self.run_bootstrap(["--asset", "whisper-default", "--asset", "whisper-optional", "--plan"],
                                      manifest, models)
            self.assertEqual(both.returncode, 0, both.stderr)
            self.assertIn("whisper-default:", both.stdout)
            self.assertIn("whisper-optional:", both.stdout)

            default_only = self.run_bootstrap(["--stt", "--plan"], manifest, models)
            self.assertEqual(default_only.returncode, 0, default_only.stderr)
            self.assertNotIn("whisper-optional", default_only.stdout)

            unknown = self.run_bootstrap(["--asset", "whisper-missing", "--plan"], manifest, models)
            self.assertEqual(unknown.returncode, 2)
            self.assertIn("unknown model asset: whisper-missing", unknown.stderr)

            mixed = self.run_bootstrap(["--stt", "--asset", "whisper-optional", "--plan"], manifest, models)
            self.assertEqual(mixed.returncode, 2)
            self.assertFalse(models.exists())

    def test_verify_only_with_asset_checks_only_that_asset(self) -> None:
        payload = b"optional verified bytes"
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            models = base / "models"
            optional = self.asset(payload, "whisper-optional") | {"default": False}
            destination = models / optional["install"]
            destination.parent.mkdir(parents=True)
            destination.write_bytes(payload)
            # The default asset is absent: verifying only the optional one must pass.
            manifest = base / "manifest.json"
            manifest.write_text(json.dumps({"schema": 1, "assets": [
                self.asset(b"absent default", "whisper-default"), optional]}), encoding="utf-8")
            verified = self.run_bootstrap(["--asset", "whisper-optional", "--verify-only"], manifest, models)
            self.assertEqual(verified.returncode, 0, verified.stderr)
            self.assertIn("verified existing whisper-optional", verified.stdout)
            destination.write_bytes(b"x" * len(payload))
            tampered = self.run_bootstrap(["--asset", "whisper-optional", "--verify-only"], manifest, models)
            self.assertNotEqual(tampered.returncode, 0)
            self.assertIn("SHA-256 mismatch for whisper-optional", tampered.stderr)
            self.assertEqual(destination.read_bytes(), b"x" * len(payload))

    def test_install_prints_unchanged_progress_lines_for_selected_asset(self) -> None:
        import contextlib
        import re
        import signal
        payload = b"p" * 4096
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            models = base / "models"
            optional = self.asset(payload, "whisper-optional") | {"default": False}
            manifest = base / "manifest.json"
            manifest.write_text(json.dumps({"schema": 1, "assets": [optional]}), encoding="utf-8")
            original_install = BOOTSTRAP.install_asset
            original_argv = sys.argv
            original_handler = signal.getsignal(signal.SIGTERM)
            BOOTSTRAP.install_asset = lambda asset, root, progress=None: original_install(
                asset, root, opener=lambda *_a, **_k: FakeResponse(payload), progress=progress)
            sys.argv = ["model_bootstrap.py", "--manifest", str(manifest), "--models-root", str(models),
                        "--asset", "whisper-optional"]
            output = io.StringIO()
            try:
                with contextlib.redirect_stdout(output):
                    status = BOOTSTRAP.main()
            finally:
                BOOTSTRAP.install_asset = original_install
                sys.argv = original_argv
                signal.signal(signal.SIGTERM, original_handler)
            self.assertEqual(status, 0)
            lines = output.getvalue().splitlines()
            self.assertIn(f"progress whisper-optional {len(payload)} {len(payload)}", lines)
            for line in lines:
                if line.startswith("progress "):
                    self.assertRegex(line, re.compile(r"^progress whisper-optional \d+ \d+$"))
            self.assertIn("activated verified whisper-optional", lines)
            self.assertEqual((models / optional["install"]).read_bytes(), payload)

    def test_termination_signal_removes_partial_download(self) -> None:
        import signal
        payload = b"0123456789"

        class TerminatedResponse(FakeResponse):
            reads = 0

            def read(self, size: int | None = -1) -> bytes:
                self.reads += 1
                if self.reads == 2:
                    os.kill(os.getpid(), signal.SIGTERM)
                return super().read(2)

        original_handler = signal.getsignal(signal.SIGTERM)
        try:
            BOOTSTRAP.stop_on_termination()
            with tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                with self.assertRaises(KeyboardInterrupt):
                    BOOTSTRAP.install_asset(self.asset(payload), root,
                                            opener=lambda *_a, **_k: TerminatedResponse(payload))
                self.assertFalse((root / "whisper/whisper-test.bin").exists())
                self.assertEqual(list((root / "whisper").glob("*.part")), [])
        finally:
            signal.signal(signal.SIGTERM, original_handler)

    def test_valid_download_enforces_size_and_hash_then_activates(self) -> None:
        payload = b"verified model bytes"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            progress: list[tuple[int, int]] = []
            result = BOOTSTRAP.install_asset(
                self.asset(payload),
                root,
                opener=lambda *_a, **_k: FakeResponse(payload),
                progress=lambda copied, expected: progress.append((copied, expected)),
            )
            destination = root / "whisper/whisper-test.bin"
            self.assertEqual(destination.read_bytes(), payload)
            self.assertIn("activated verified", result)
            self.assertEqual(progress[-1], (len(payload), len(payload)))
            self.assertEqual(list(destination.parent.glob("*.part")), [])

    def test_repair_replaces_zero_and_same_size_corrupt_models(self) -> None:
        payload = b"verified model bytes"
        for corrupt in (b"", b"x" * len(payload)):
            with self.subTest(corrupt_size=len(corrupt)), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                destination = root / "whisper/whisper-test.bin"
                destination.parent.mkdir(parents=True)
                destination.write_bytes(corrupt)
                result = BOOTSTRAP.install_asset(self.asset(payload), root,
                    opener=lambda *_a, **_k: FakeResponse(payload))
                self.assertIn("activated verified", result)
                self.assertEqual(destination.read_bytes(), payload)

    def test_verify_repair_does_not_download_valid_existing_model(self) -> None:
        payload = b"verified model bytes"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            destination = root / "whisper/whisper-test.bin"
            destination.parent.mkdir(parents=True)
            destination.write_bytes(payload)
            def unexpected_download(*args, **kwargs):
                self.fail("valid existing model must not download")
            result = BOOTSTRAP.install_asset(self.asset(payload), root, opener=unexpected_download)
            self.assertIn("verified existing", result)

    def test_wrong_hash_preserves_existing_file(self) -> None:
        expected = b"new reviewed bytes"
        existing = b"known good previous bytes"
        wrong = b"x" * len(expected)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            destination = root / "whisper/whisper-test.bin"
            destination.parent.mkdir(parents=True)
            destination.write_bytes(existing)
            with self.assertRaisesRegex(RuntimeError, "SHA-256 mismatch"):
                BOOTSTRAP.install_asset(self.asset(expected), root, opener=lambda *_a, **_k: FakeResponse(wrong))
            self.assertEqual(destination.read_bytes(), existing)
            self.assertEqual(list(destination.parent.glob("*.part")), [])

    def test_interrupted_download_preserves_existing_file(self) -> None:
        payload = b"complete"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            destination = root / "whisper/whisper-test.bin"
            destination.parent.mkdir(parents=True)
            destination.write_bytes(b"known-good")
            with self.assertRaisesRegex(OSError, "interrupted"):
                BOOTSTRAP.install_asset(self.asset(payload), root, opener=lambda *_a, **_k: InterruptedResponse(payload))
            self.assertEqual(destination.read_bytes(), b"known-good")
            self.assertEqual(list(destination.parent.glob("*.part")), [])

    def test_existing_exact_asset_avoids_network(self) -> None:
        payload = b"already verified"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            destination = root / "whisper/whisper-test.bin"
            destination.parent.mkdir(parents=True)
            destination.write_bytes(payload)
            def forbidden(*_args, **_kwargs):
                raise AssertionError("network must not be used")
            result = BOOTSTRAP.install_asset(self.asset(payload), root, opener=forbidden)
            self.assertIn("verified existing", result)

    def test_verify_only_accepts_exact_assets_and_never_mutates_or_downloads(self) -> None:
        payload = b"already verified"
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            models = base / "models"
            destination = models / "whisper/whisper-test.bin"
            destination.parent.mkdir(parents=True)
            destination.write_bytes(payload)
            manifest = base / "manifest.json"
            manifest.write_text(
                json.dumps({"schema": 1, "assets": [self.asset(payload)]}),
                encoding="utf-8",
            )
            result = subprocess.run(
                [
                    str(ROOT / "scripts/bootstrap-models.sh"),
                    "--stt",
                    "--verify-only",
                ],
                env=os.environ
                | {
                    "VOICEHUB_MODELS_ROOT": str(models),
                    "VOICEHUB_MODEL_MANIFEST": str(manifest),
                },
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Verified selected model assets", result.stdout)
            destination.write_bytes(b"tampered")
            failed = subprocess.run(
                [
                    str(ROOT / "scripts/bootstrap-models.sh"),
                    "--stt",
                    "--verify-only",
                ],
                env=os.environ
                | {
                    "VOICEHUB_MODELS_ROOT": str(models),
                    "VOICEHUB_MODEL_MANIFEST": str(manifest),
                },
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(failed.returncode, 0)
            self.assertEqual(destination.read_bytes(), b"tampered")

    def test_plan_mode_does_not_create_model_root_and_rejects_two_selectors(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            model_root = base / "absent-models"
            manifest = base / "manifest.json"
            payload = b"x"
            manifest.write_text(json.dumps({"schema": 1, "assets": [self.asset(payload)]}), encoding="utf-8")
            env = os.environ | {"VOICEHUB_MODELS_ROOT": str(model_root), "VOICEHUB_MODEL_MANIFEST": str(manifest)}
            result = subprocess.run([str(ROOT / "scripts/bootstrap-models.sh"), "--stt", "--plan"], env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(model_root.exists())
            self.assertIn("Plan only", result.stdout)
            invalid = subprocess.run([str(ROOT / "scripts/bootstrap-models.sh"), "--stt", "--all", "--plan"], env=env, text=True, capture_output=True)
            self.assertEqual(invalid.returncode, 2)


@unittest.skipUnless(sys.platform == "darwin", "doctor-macos-source.sh intentionally refuses to run off macOS")
class MacOSSourceDoctorTests(unittest.TestCase):
    def make_executable(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        path.chmod(0o755)

    def fixture(self, base: Path) -> tuple[dict[str, str], Path]:
        payload = b"tiny-large-v3-fixture"
        models = base / "models"
        model = models / "whisper/ggml-large-v3.bin"
        model.parent.mkdir(parents=True)
        model.write_bytes(payload)
        manifest = base / "manifest.json"
        manifest.write_text(json.dumps({"schema": 1, "assets": [{
            "id": "whisper-large-v3", "install": "whisper/ggml-large-v3.bin",
            "url": "https://example.invalid/model", "bytes": len(payload),
            "sha256": hashlib.sha256(payload).hexdigest(),
        }]}), encoding="utf-8")
        runtime = base / "runtime"
        whisper = runtime / "bin/whisper-real"
        ffmpeg = base / "bin/ffmpeg"
        ffprobe = base / "bin/ffprobe"
        for path in (whisper, ffmpeg, ffprobe):
            self.make_executable(path)
        env = os.environ | {
            "PATH": "/usr/bin:/bin",
            "VOICEHUB_MODELS_ROOT": str(models),
            "VOICEHUB_MODEL_MANIFEST": str(manifest),
            "VOICEHUB_WHISPER_RUNTIME_ROOT": str(runtime),
            "VOICEHUB_FFMPEG": str(ffmpeg),
            "VOICEHUB_FFPROBE": str(ffprobe),
        }
        return env, whisper

    def test_doctor_accepts_pinned_runtime_fallback_and_valid_model(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            env, whisper = self.fixture(Path(temporary))
            result = subprocess.run([str(ROOT / "scripts/doctor-macos-source.sh")], env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(str(whisper), result.stdout)
            self.assertIn("prerequisites are ready", result.stdout)

    def test_doctor_reports_explicit_missing_dependencies_without_mutation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            env, _ = self.fixture(base)
            model_root = base / "models"
            before = sorted(p.relative_to(model_root) for p in model_root.rglob("*"))
            env.update({
                "VOICEHUB_WHISPER_CLI": str(base / "missing-whisper"),
                "VOICEHUB_FFMPEG": str(base / "missing-ffmpeg"),
                "VOICEHUB_FFPROBE": str(base / "missing-ffprobe"),
            })
            result = subprocess.run([str(ROOT / "scripts/doctor-macos-source.sh")], env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertIn("MISSING OR INCOMPATIBLE whisper-cli", result.stdout)
            self.assertIn("MISSING OR INCOMPATIBLE ffmpeg", result.stdout)
            self.assertEqual(before, sorted(p.relative_to(model_root) for p in model_root.rglob("*")))

    def test_default_model_and_runtime_override_are_wired_into_swift(self) -> None:
        models = (ROOT / "VoiceHub/Sources/VoiceCore/EngineModels.swift").read_text(encoding="utf-8")
        self.assertIn('static let largeV3 = STTModel(rawValue: "large-v3")', models)
        self.assertIn('environment["VOICEHUB_WHISPER_RUNTIME_ROOT"]', models)
        self.assertIn('environment["VOICEHUB_APP_SUPPORT_DIR"]', models)
        self.assertIn('"\\(whisperRuntimeRoot)/bin/whisper-real"', models)
        wrapper = (ROOT / "VoiceHub/build/whisper_wrapper.sh").read_text(encoding="utf-8")
        self.assertIn("VOICEHUB_FFMPEG", wrapper)


if __name__ == "__main__":
    unittest.main()
