"""Read-aloud speed reaches Kokoro through the two speak scripts.

No model and no audio: a stub interpreter stands in for the Kokoro Python and
records the arguments kokoro-synth.sh hands it, and the script's own
`parse_speed` is lifted out of its Python block and run on its own.
"""

import ast
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SYNTH = ROOT / "VoiceHub" / "kokoro-synth.sh"
SPEAK = ROOT / "VoiceHub" / "voicehub-speak.sh"

STUB_PYTHON = """#!/bin/bash
# Stand-in for the Kokoro interpreter: record argv, write a non-empty WAV.
cat > /dev/null
printf '%s\\n' "$@" > "$STUB_ARGS"
printf 'RIFF' > "$5"
"""

STUB_RECORDER = """#!/bin/bash
cat > /dev/null 2>&1 || true
printf '%s\\n' "$@" > "$STUB_ARGS"
"""


def python_block(script: Path) -> str:
    text = script.read_text(encoding="utf-8")
    start = text.index("<< 'PYEOF'\n") + len("<< 'PYEOF'\n")
    return text[start:text.index("\nPYEOF\n", start)]


def write_executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def clean_environment(**extra: str) -> dict:
    env = {key: value for key, value in os.environ.items() if not key.startswith("VOICEHUB_")}
    env.update(extra)
    return env


class ParseSpeedTests(unittest.TestCase):
    def setUp(self) -> None:
        module = ast.parse(python_block(SYNTH))
        functions = [node for node in module.body if isinstance(node, ast.FunctionDef) and node.name == "parse_speed"]
        self.assertEqual(len(functions), 1, "kokoro-synth.sh defines parse_speed once")
        namespace: dict = {}
        isolated = ast.Module(body=[ast.Import(names=[ast.alias(name="math")])] + functions, type_ignores=[])
        exec(compile(ast.fix_missing_locations(isolated), str(SYNTH), "exec"), namespace)
        self.parse_speed = namespace["parse_speed"]

    def test_valid_speeds_pass_through(self) -> None:
        for raw, expected in [("1.25", 1.25), ("0.5", 0.5), ("2.0", 2.0), (" 1.5 ", 1.5), ("1", 1.0)]:
            self.assertEqual(self.parse_speed(raw), expected, raw)

    def test_out_of_range_is_clamped(self) -> None:
        self.assertEqual(self.parse_speed("0.1"), 0.5)
        self.assertEqual(self.parse_speed("-3"), 0.5)
        self.assertEqual(self.parse_speed("5"), 2.0)

    def test_anything_else_is_normal_speed(self) -> None:
        for raw in ["", None, "fast", "nan", "inf", "-inf", "1.2.3"]:
            self.assertEqual(self.parse_speed(raw), 1.0, repr(raw))

    def test_synthesis_uses_the_parsed_speed_and_keeps_the_guards(self) -> None:
        block = python_block(SYNTH)
        self.assertIn('speed = parse_speed(sys.argv[8] if len(sys.argv) > 8 else "")', block)
        self.assertIn('kokoro.create(text, voice=voice["id"], speed=speed, lang=voice["lang"])', block)
        self.assertIn("_kokoro_onnx.Kokoro._create_audio = _safe_create_audio", block, "off-by-one guard")
        self.assertIn("EspeakConfig(", block, "espeak space workaround")


@unittest.skipUnless(sys.platform == "darwin", "macOS speak scripts")
class ScriptArgumentTests(unittest.TestCase):
    def run_synth(self, *arguments: str) -> list:
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / "home"
            (home / "models" / "kokoro" / "runtime").mkdir(parents=True)
            write_executable(home / "python" / "bin" / "python3", STUB_PYTHON)
            text = Path(directory) / "input.txt"
            text.write_text("Hello there.", encoding="utf-8")
            out = Path(directory) / "out.wav"
            record = Path(directory) / "args.txt"
            env = clean_environment(VOICEHUB_HOME=str(home), STUB_ARGS=str(record))
            result = subprocess.run(["bash", str(SYNTH), str(text), str(out), str(Path(directory) / "config.json"),
                                     *arguments], env=env, capture_output=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            self.assertTrue(out.exists())
            return record.read_text(encoding="utf-8").split("\n")[:-1]

    def test_synth_passes_speed_as_the_eighth_script_argument(self) -> None:
        argv = self.run_synth("am_liam", "1.25")
        self.assertEqual(argv[:3], ["-I", "-B", "-"])
        script_args = argv[3:]   # what the Python block sees as sys.argv[1:]
        self.assertEqual(len(script_args), 8)
        self.assertEqual(script_args[3], "am_liam")
        self.assertTrue(script_args[4].endswith("kokoro-voices.json"))
        self.assertTrue(script_args[5].endswith("kokoro-v1.0.onnx"))
        self.assertTrue(script_args[6].endswith("voices-v1.0.bin"))
        self.assertEqual(script_args[7], "1.25")

    def test_synth_without_speed_keeps_the_old_call(self) -> None:
        for arguments in [(), ("",), ("bf_emma",)]:
            script_args = self.run_synth(*arguments)[3:]
            self.assertEqual(len(script_args), 8, arguments)
            self.assertEqual(script_args[7], "", "empty speed: the Python block uses normal speed")

    def run_speak(self, *arguments: str) -> list:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            speak = root / "voicehub-speak.sh"
            speak.write_bytes(SPEAK.read_bytes())
            speak.chmod(0o700)
            record = root / "args.txt"
            write_executable(root / "kokoro-synth.sh", STUB_RECORDER)
            player = root / "player"
            write_executable(player, "#!/bin/bash\nexit 0\n")
            env = clean_environment(VOICEHUB_PLAYBACK_DIR=str(root / "playback"), VOICEHUB_MPV=str(player),
                                    STUB_ARGS=str(record))
            result = subprocess.run(["bash", str(speak), *arguments], input=b"Hello there.", env=env,
                                    capture_output=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            return record.read_text(encoding="utf-8").split("\n")[:-1]

    def test_speak_passes_voice_and_speed_through(self) -> None:
        argv = self.run_speak("config.json", "am_liam", "0.75")
        self.assertEqual(argv[2:], ["config.json", "am_liam", "0.75"])

    def test_speak_without_new_arguments_passes_empty_ones(self) -> None:
        self.assertEqual(self.run_speak("config.json")[2:], ["config.json", "", ""])
        self.assertEqual(self.run_speak()[2:], ["", "", ""])


if __name__ == "__main__":
    unittest.main()
