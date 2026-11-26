import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
SUPERVISOR = ROOT / 'VoiceHub/helper_supervisor.py'


class HelperSecurityTests(unittest.TestCase):
    def supervised(self, code, timeout=2, limit=4096):
        return subprocess.run([sys.executable, '-I', '-B', str(SUPERVISOR), str(timeout), str(limit),
                               sys.executable, '-I', '-B', '-c', code], capture_output=True, timeout=5)

    def test_success_preserves_output(self):
        result = self.supervised('print("complete")')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b'complete\n')

    def test_retry_cancelled_before_spawn_never_starts(self):
        result = subprocess.run([sys.executable, '-I', '-B', str(SUPERVISOR), '--cancel-on-stdin-eof', '20', '4096',
                                 sys.executable, '-c', 'print("unexpected launch")'],
                                input=b'', capture_output=True, timeout=3)
        self.assertEqual(result.returncode, 124)
        self.assertEqual(result.stdout, b'')

    def test_preemption_reaps_a_term_ignoring_whisper_decoder(self):
        with tempfile.TemporaryDirectory() as directory:
            decoder = Path(directory) / 'decoder'
            marker = Path(directory) / 'start'
            term = Path(directory) / 'term'
            decoder.write_text(f'''#!{sys.executable}
import os, signal, time
from pathlib import Path
signal.signal(signal.SIGTERM, lambda *_: Path({str(term)!r}).touch())
Path({str(marker)!r}).write_text(f"{{os.getpid()}} {{os.getppid()}}\\n")
time.sleep(10)
''')
            decoder.chmod(0o700)
            wrapper = ROOT / 'VoiceHub/build/whisper_wrapper.sh'
            with subprocess.Popen([sys.executable, '-I', '-B', str(SUPERVISOR), '--cancel-on-stdin-eof', '12', '4096',
                                   str(wrapper), '--voicehub-decoder', str(decoder), '--voicehub-retry-chunk', '--no-timestamps'],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL) as proc:
                pipe = proc.stdin
                assert pipe is not None
                try:
                    deadline = time.monotonic() + 5
                    while not (marker.exists() and marker.read_text().endswith('\n')) and time.monotonic() < deadline:
                        self.assertIsNone(proc.poll())
                        time.sleep(0.01)
                    pid, ppid = map(int, marker.read_text().split())
                    self.assertEqual(ppid, proc.pid, 'supervisor must be the decoder parent')
                    pipe.close()
                    self.assertEqual(proc.wait(timeout=3), 124)
                    self.assertTrue(term.exists(), 'decoder did not receive SIGTERM before SIGKILL')
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)  # A zombie would still have a PID.
                finally:
                    pipe.close()
                    if proc.poll() is None:
                        proc.terminate()

    def test_timeout_kills_descendants(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / 'orphan'
            descendant = f'import time, signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(1); open({str(marker)!r}, "w").write("orphan")'
            code = f'import subprocess, sys, time, signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); subprocess.Popen([sys.executable, "-c", {descendant!r}]); time.sleep(20)'
            result = self.supervised(code, timeout=0.15)
            self.assertEqual(result.returncode, 124)
            time.sleep(1)
            self.assertFalse(marker.exists())

    def test_file_growth_is_bounded(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'oversize'
            # Surface write errors during close rather than in an implicit finalizer.
            result = self.supervised(f'with open({str(output)!r}, "wb") as handle: handle.write(b"x" * 100000)')
            self.assertNotEqual(result.returncode, 0)
            self.assertLessEqual(output.stat().st_size, 4096)

    def test_output_growth_cannot_block_or_escape(self):
        result = self.supervised('import os;\nwhile True: os.write(1, b"x" * 4096)')
        self.assertNotEqual(result.returncode, 0)
        self.assertLessEqual(len(result.stdout), 1024 * 1024)

    def test_speech_scripts_start_under_the_supervisor_file_limit(self):
        # Issue #37: the app runs these scripts under helper_supervisor.py's
        # 128 MiB RLIMIT_FSIZE. A script that tries to raise the limit dies
        # with EPERM under `set -e` before Kokoro runs ("failed 1").
        import resource
        limit = 128 * 1024 * 1024
        def lowered():
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))
        for name in ('voicehub-speak.sh', 'kokoro-synth.sh'):
            with self.subTest(script=name):
                result = subprocess.run(['/bin/bash', str(ROOT / 'VoiceHub' / name)], preexec_fn=lowered,
                                        stdin=subprocess.DEVNULL, capture_output=True, timeout=20,
                                        env={'PATH': '/usr/bin:/bin', 'HOME': tempfile.gettempdir()})
                self.assertNotIn(b'cannot modify limit', result.stderr, result.stderr[-400:])
                self.assertNotIn(b'Operation not permitted', result.stderr, result.stderr[-400:])

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS playback shell')
    def test_playback_private_files_atomic_lock_and_failure_cleanup(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copy2(ROOT / 'VoiceHub/voicehub-speak.sh', root)
            synth = root / 'kokoro-synth.sh'
            synth.write_text('#!/bin/bash\nprintf started > "$VOICEHUB_PLAYBACK_DIR/started"\nsleep 0.5\nexit 1\n')
            synth.chmod(0o700)
            playback = root / 'playback'
            env = {**os.environ, 'VOICEHUB_PLAYBACK_DIR': str(playback)}
            process = subprocess.Popen(['bash', str(root / 'voicehub-speak.sh')], stdin=subprocess.PIPE, env=env)
            process.stdin.write(b'private text')
            process.stdin.close()
            deadline = time.monotonic() + 2
            while not (playback / 'started').exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue((playback / 'started').exists())
            self.assertEqual(playback.stat().st_mode & 0o777, 0o700)
            inputs = list(playback.glob('job.*/input.txt'))
            self.assertEqual(len(inputs), 1)
            self.assertEqual(inputs[0].stat().st_mode & 0o777, 0o600)
            contender = subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'other', env=env)
            self.assertNotEqual(contender.returncode, 0)
            self.assertTrue(inputs[0].exists())
            self.assertNotEqual(process.wait(timeout=3), 0)
            self.assertFalse((playback / 'lock').exists())
            self.assertEqual(list(playback.glob('job.*')), [])

    def _speak_fixture(self, root, synth_body):
        shutil.copy2(ROOT / 'VoiceHub/voicehub-speak.sh', root)
        synth = root / 'kokoro-synth.sh'
        synth.write_text('#!/bin/bash\n' + synth_body)
        synth.chmod(0o700)
        playback = root / 'playback'
        playback.mkdir(mode=0o700)
        env = {**os.environ, 'VOICEHUB_PLAYBACK_DIR': str(playback), 'VOICEHUB_HOME': '1'}
        return playback, env

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS playback shell')
    def test_dead_owner_lock_is_reclaimed(self):
        # A SIGKILLed caller leaves lock/pid naming a dead process: the next
        # Speak must reclaim it instead of being refused forever.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            playback, env = self._speak_fixture(root, 'printf ran > "$VOICEHUB_PLAYBACK_DIR/ran"\nexit 1\n')
            dead = subprocess.Popen(['/bin/sleep', '0'])
            dead.wait()
            (playback / 'lock').mkdir(mode=0o700)
            (playback / 'lock/pid').write_text(f'{dead.pid}\n')
            (playback / 'job.STALE').mkdir()
            result = subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'hi', env=env, timeout=10)
            self.assertTrue((playback / 'ran').exists(), 'synthesis never started: stale lock still refused')
            self.assertEqual(result.returncode, 1)  # the stub synth fails; lock is still released
            self.assertFalse((playback / 'lock').exists())
            self.assertFalse((playback / 'job.STALE').exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS playback shell')
    def test_ownerless_old_lock_is_reclaimed_but_fresh_one_is_not(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            playback, env = self._speak_fixture(root, 'printf ran > "$VOICEHUB_PLAYBACK_DIR/ran"\nexit 1\n')
            lock = playback / 'lock'
            lock.mkdir(mode=0o700)
            fresh = subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'hi', env=env, timeout=10)
            self.assertEqual(fresh.returncode, 75)
            self.assertTrue(lock.exists())
            old = time.time() - 60
            os.utime(lock, (old, old))
            subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'hi', env=env, timeout=10)
            self.assertTrue((playback / 'ran').exists())
            self.assertFalse(lock.exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS playback shell')
    def test_live_owner_lock_refuses_with_busy_status(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            playback, env = self._speak_fixture(root, 'printf started > "$VOICEHUB_PLAYBACK_DIR/started"\nsleep 2\nexit 1\n')
            owner = subprocess.Popen(['bash', str(root / 'voicehub-speak.sh')], stdin=subprocess.PIPE, env=env)
            owner.stdin.write(b'first')
            owner.stdin.close()
            deadline = time.monotonic() + 3
            while not (playback / 'started').exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            contender = subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'second', env=env, timeout=10)
            self.assertEqual(contender.returncode, 75)
            self.assertTrue((playback / 'lock').exists())
            owner.wait(timeout=5)
            self.assertFalse((playback / 'lock').exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS playback shell')
    def test_reused_pid_of_another_program_does_not_hold_lock(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            playback, env = self._speak_fixture(root, 'printf ran > "$VOICEHUB_PLAYBACK_DIR/ran"\nexit 1\n')
            other = subprocess.Popen(['/bin/sleep', '5'])
            try:
                (playback / 'lock').mkdir(mode=0o700)
                (playback / 'lock/pid').write_text(f'{other.pid}\n')
                subprocess.run(['bash', str(root / 'voicehub-speak.sh')], input=b'hi', env=env, timeout=10)
                self.assertTrue((playback / 'ran').exists())
            finally:
                other.kill()
                other.wait()


if __name__ == '__main__':
    unittest.main()
