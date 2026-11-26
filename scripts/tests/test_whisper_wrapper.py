from __future__ import annotations

import os
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WRAPPER_SOURCE = REPOSITORY_ROOT / "VoiceHub" / "build" / "whisper_wrapper.sh"


class WhisperWrapperSilenceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "VoiceHub_HOME"
        (self.root / "bin").mkdir(parents=True)
        (self.root / "python" / "bin").mkdir(parents=True)
        (self.root / "models" / "whisper").mkdir(parents=True)
        (self.root / "models" / "whisper" / "ggml-silero-vad.bin").write_bytes(b"fixture")

        self.wrapper = self.root / "bin" / "whisper"
        shutil.copy2(WRAPPER_SOURCE, self.wrapper)
        self.wrapper.chmod(self.wrapper.stat().st_mode | stat.S_IXUSR)
        # A relocated symlink to a standalone/venv Python can lose its stdlib
        # under -I (for example, looking in /install). Execute the interpreter
        # at its real invocation path instead; this fixture is not a runtime copy.
        self._write_executable(
            self.root / "python" / "bin" / "python3",
            f'#!/bin/sh\nexec {shlex.quote(sys.executable)} "$@"\n',
        )

        self.audio = Path(self.temporary.name) / "input.wav"
        self.audio.write_bytes(b"fixture")
        self.marker = Path(self.temporary.name) / "whisper-invocations"
        self.arguments = Path(self.temporary.name) / "whisper-arguments"
        self.ffmpeg_arguments = Path(self.temporary.name) / "ffmpeg-arguments"
        self._write_executable(
            self.root / "bin" / "whisper-real",
            """#!/bin/sh
printf 'called\\n' >> "$WHISPER_MARKER"
printf '%s\\n' "$@" > "$WHISPER_ARGUMENTS"
for argument in "$@"; do
    if [ "$argument" = "--vad" ]; then
        printf '%s\\n' "${WHISPER_VAD_OUTPUT:-}"
        exit "${WHISPER_VAD_EXIT_CODE:-0}"
    fi
done
printf '%s\\n' "${WHISPER_OUTPUT:-decoded speech}"
exit "${WHISPER_EXIT_CODE:-0}"
""",
        )

    @staticmethod
    def _write_executable(path: Path, content: str) -> None:
        path.write_text(content, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def _set_ffmpeg(
        self,
        *,
        mean_volume: str | None = None,
        exit_code: int = 0,
        silent_path: Path | None = None,
        failing_path: Path | None = None,
        silent_windows: tuple[str, ...] = (),
    ) -> None:
        if mean_volume is None:
            diagnostic = ""
        else:
            diagnostic = f"[Parsed_volumedetect_0] mean_volume: {mean_volume} dB\n[Parsed_volumedetect_0] max_volume: {mean_volume} dB"
        offsets = " " + " ".join(silent_windows) + " "
        self._write_executable(
            self.root / "bin" / "ffmpeg",
            f"""#!/bin/sh
audio_path=''
start=''
previous=''
for argument in "$@"; do
    case "$previous" in
        -i) audio_path="$argument" ;;
        -ss) start="$argument" ;;
    esac
    previous="$argument"
done
printf '%s\\n' "$@" >> "$FFMPEG_ARGUMENTS"
printf '%s\\n' -- >> "$FFMPEG_ARGUMENTS"
if [ -n {shlex.quote(str(failing_path) if failing_path else '')} ] && [ "$audio_path" = {shlex.quote(str(failing_path) if failing_path else '')} ]; then
    exit 1
fi
if [ -n {shlex.quote(str(silent_path) if silent_path else '')} ] && [ "$audio_path" = {shlex.quote(str(silent_path) if silent_path else '')} ]; then
    printf '%s\\n' '[Parsed_volumedetect_0] mean_volume: -inf dB' >&2
elif [ -n "$start" ] && case {shlex.quote(offsets)} in *" $start "*) true;; *) false;; esac; then
    printf '%s\\n' '[Parsed_volumedetect_0] max_volume: -91.0 dB' >&2
else
    printf '%s\\n' {diagnostic!r} >&2
fi
exit {exit_code}
""",
        )

    def _run(
        self,
        *arguments: str,
        path: str | None = None,
        whisper_output: str = "decoded speech",
        whisper_exit_code: int = 0,
        voicehub_home: bool = True,
        whisper_vad_output: str = "",
        whisper_vad_exit_code: int = 0,
        whisper_vad: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment.update(
            VOICEHUB_HOME=str(self.root),
            WHISPER_MARKER=str(self.marker),
            WHISPER_ARGUMENTS=str(self.arguments),
            WHISPER_OUTPUT=whisper_output,
            WHISPER_EXIT_CODE=str(whisper_exit_code),
            WHISPER_VAD_OUTPUT=whisper_vad_output,
            WHISPER_VAD_EXIT_CODE=str(whisper_vad_exit_code),
            FFMPEG_ARGUMENTS=str(self.ffmpeg_arguments),
        )
        environment.pop("VOICEHUB_WHISPER_VAD", None)
        if whisper_vad:
            environment["VOICEHUB_WHISPER_VAD"] = "1"
        if not voicehub_home:
            environment.pop("VOICEHUB_HOME", None)
        if path is not None:
            environment["PATH"] = path
        return subprocess.run(
            [str(self.wrapper), *arguments],
            check=False,
            capture_output=True,
            text=True,
            env=environment,
        )

    def _ffmpeg_calls(self) -> list[list[str]]:
        lines = self.ffmpeg_arguments.read_text(encoding="utf-8").splitlines()
        calls: list[list[str]] = []
        current: list[str] = []
        for line in lines:
            if line == "--":
                calls.append(current)
                current = []
            else:
                current.append(line)
        self.assertEqual(current, [], "unterminated ffmpeg argument capture")
        return calls

    @staticmethod
    def _expected_ffmpeg_call(audio: Path) -> list[str]:
        return [
            "-hide_banner",
            "-nostdin",
            "-protocol_whitelist", "file", "-format_whitelist", "wav",
            "-i",
            str(audio),
            "-af",
            "volumedetect",
            "-f",
            "null",
            "-",
        ]

    def test_effectively_silent_audio_returns_empty_without_decoding(self) -> None:
        self._set_ffmpeg(mean_volume="-inf")

        result = self._run("-f", str(self.audio))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertFalse(self.marker.exists(), "silent audio reached whisper.cpp")
        self.assertEqual(self._ffmpeg_calls(), [self._expected_ffmpeg_call(self.audio)])

    def test_quiet_real_audio_above_threshold_is_decoded(self) -> None:
        self._set_ffmpeg(mean_volume="-58.3")

        result = self._run("-l", "en", f"--file={self.audio}", "--no-timestamps")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")
        forwarded = self.arguments.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            forwarded,
            [
                "-l", "en", "--file", str(self.audio), "--no-timestamps",
                "-mc", "224", "-et", "2.0", "-lpt", "-0.5",
            ],
        )
        self.assertNotIn(f"--file={self.audio}", forwarded)

    def test_external_decoder_preserves_untimed_repeats_and_gets_guardrails(self) -> None:
        self._set_ffmpeg(mean_volume="-20.0")
        external = self.root.parent / "external decoder"
        shutil.move(self.root / "bin" / "whisper-real", external)
        text = "Do not close the valve. Do not close the valve. Log the pressure."
        result = self._run(
            "--voicehub-decoder", str(external), "-f", str(self.audio), voicehub_home=False,
            whisper_output=text,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), text)
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")
        self.assertEqual(self.arguments.read_text(encoding="utf-8").splitlines(),
                         ["-f", str(self.audio), "-mc", "224", "-et", "2.0", "-lpt", "-0.5"])

    def test_timed_sentence_repeats_are_kept_if_spoken_and_removed_if_silent(self) -> None:
        decoded = ("[00:00:00.000 --> 00:00:02.000]   Do not close the valve.\n"
                   "[00:00:02.000 --> 00:00:04.000]   Do not close the valve.\n"
                   "[00:00:04.000 --> 00:00:06.000]   Log the pressure.")
        for silent_windows, expected in (
            ((), "Do not close the valve. Do not close the valve. Log the pressure."),
            (("2.000",), "Do not close the valve. Log the pressure."),
        ):
            with self.subTest(silent_windows=silent_windows):
                self._set_ffmpeg(mean_volume="-58.3", silent_windows=silent_windows)
                result = self._run("--voicehub-segment-timing", "-f", str(self.audio), "--no-timestamps", whisper_output=decoded)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)
        self.assertNotIn("--no-timestamps", self.arguments.read_text().splitlines())

    def test_timed_short_phrase_loop_collapses_only_silent_windows(self) -> None:
        decoded = ("[00:00:00.000 --> 00:00:01.000]   red bay\n"
                   "[00:00:01.000 --> 00:00:02.000]   red bay\n"
                   "[00:00:02.000 --> 00:00:03.000]   red bay\n"
                   "[00:00:03.000 --> 00:00:04.000]   red bayonet display.")
        self._set_ffmpeg(mean_volume="-20.0", silent_windows=("1.000", "2.000"))
        result = self._run("--voicehub-segment-timing", "-f", str(self.audio), "--no-timestamps", whisper_output=decoded)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "red bay red bayonet display.")

    def test_invalid_external_decoder_fails_closed(self) -> None:
        self._set_ffmpeg(mean_volume="-20.0")
        result = self._run("--voicehub-decoder", "relative", "-f", str(self.audio))
        self.assertEqual(result.returncode, 127, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertFalse(self.marker.exists())

    def test_silent_first_input_does_not_hide_later_speech(self) -> None:
        speech = Path(self.temporary.name) / "speech.wav"
        speech.write_bytes(b"speech")
        self._set_ffmpeg(mean_volume="-20.0", silent_path=self.audio)

        result = self._run("-f", str(self.audio), "-f", str(speech))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")
        forwarded = self.arguments.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            forwarded[:4],
            ["-f", str(self.audio), "-f", str(speech)],
        )
        self.assertEqual(
            self._ffmpeg_calls(),
            [
                self._expected_ffmpeg_call(self.audio),
                self._expected_ffmpeg_call(speech),
            ],
        )

    def test_all_silent_repeated_inputs_are_each_probed_before_suppression(self) -> None:
        second = Path(self.temporary.name) / "second-silent.wav"
        second.write_bytes(b"silent")
        self._set_ffmpeg(mean_volume="-inf")

        result = self._run("-f", str(self.audio), "--file", str(second))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertFalse(self.marker.exists(), "all-silent inputs reached whisper.cpp")
        self.assertEqual(
            self._ffmpeg_calls(),
            [
                self._expected_ffmpeg_call(self.audio),
                self._expected_ffmpeg_call(second),
            ],
        )

    def test_later_probe_failure_fails_open_to_decoding(self) -> None:
        failing = Path(self.temporary.name) / "probe-failure.wav"
        failing.write_bytes(b"fixture")
        self._set_ffmpeg(
            mean_volume="-20.0",
            silent_path=self.audio,
            failing_path=failing,
        )

        result = self._run("-f", str(self.audio), "-f", str(failing))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")
        self.assertEqual(
            self._ffmpeg_calls(),
            [
                self._expected_ffmpeg_call(self.audio),
                self._expected_ffmpeg_call(failing),
            ],
        )

    def test_missing_ffmpeg_fails_open_to_decoding(self) -> None:
        minimal_path = Path(self.temporary.name) / "minimal-path"
        minimal_path.mkdir()
        (minimal_path / "dirname").symlink_to("/usr/bin/dirname")

        result = self._run("-f", str(self.audio), path=str(minimal_path))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")

    def test_measurement_failure_fails_open_to_decoding(self) -> None:
        self._set_ffmpeg(exit_code=1)

        result = self._run("-f", str(self.audio))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")

    def test_successful_unparseable_measurement_fails_open_to_decoding(self) -> None:
        self._set_ffmpeg()

        result = self._run("-f", str(self.audio))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8"), "called\n")

    def test_decoder_output_and_nonzero_status_are_preserved(self) -> None:
        self._set_ffmpeg(mean_volume="-20.0")

        result = self._run(
            "-f", str(self.audio),
            whisper_output="partial output",
            whisper_exit_code=42,
        )

        self.assertEqual(result.returncode, 42)
        self.assertEqual(result.stdout.strip(), "partial output")

    def test_vad_failure_retries_once_without_vad(self) -> None:
        self._set_ffmpeg(mean_volume="-20.0")

        result = self._run(
            "-f", str(self.audio),
            voicehub_home=False,
            whisper_vad=True,
            whisper_output="retry success",
            whisper_vad_output="partial VAD output",
            whisper_vad_exit_code=42,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "retry success")
        self.assertEqual(
            self.marker.read_text(encoding="utf-8").splitlines(),
            ["called", "called"],
        )
        final_arguments = self.arguments.read_text(encoding="utf-8").splitlines()
        self.assertNotIn("--vad", final_arguments)

    def test_source_install_does_not_use_vad_by_default(self) -> None:
        # STT tail drop: the tuned VAD path dropped speech after a pause.
        self._set_ffmpeg(mean_volume="-20.0")

        result = self._run("-f", str(self.audio), voicehub_home=False)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "decoded speech")
        self.assertEqual(self.marker.read_text(encoding="utf-8").splitlines(), ["called"])
        self.assertNotIn("--vad", self.arguments.read_text(encoding="utf-8").splitlines())


if __name__ == "__main__":
    unittest.main()
