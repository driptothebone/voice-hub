"""Offline distribution-policy tests; no real keys, Apple upload or app launch."""
import importlib.util
import json
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'developer_id_release.py'
spec = importlib.util.spec_from_file_location('developer_id_release', SCRIPT)
assert spec is not None and spec.loader is not None
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
TEAM = 'TEAM000001'
IDENTITY = 'A' * 40


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.app = self.root / 'input' / 'Voice Hub.app'
        self.output = self.root / 'output' / 'Voice Hub.app'
        self.calls = []
        guard = patch.object(release, 'storage_guard', return_value=40)
        self.storage_guard = guard.start()
        self.addCleanup(guard.stop)
        self.bad_team = False
        self.notary_status = 'Accepted'
        self.fail_tool = None
        for relative in ('Contents/MacOS/VoiceApp', 'Contents/MacOS/voice-hub',
                         'Contents/PlugIns/VoiceWidget.appex/Contents/MacOS/VoiceWidget',
                         'Contents/Resources/VoiceHub_HOME/bin/ffmpeg',
                         'Contents/Resources/VoiceHub_HOME/bin/ffprobe',
                         'Contents/Resources/VoiceHub_HOME/bin/whisper-real',
                         'Contents/Resources/VoiceHub_HOME/python/bin/python3',
                         'Contents/Resources/VoiceHub_HOME/python/lib/native.so'):
            path = self.app / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'\xcf\xfa\xed\xfe' + relative.encode())
        info = self.app / 'Contents/Info.plist'
        info.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.driptothebone.voicehub', 'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '1.0.0'}))
        (self.app / 'Contents/PlugIns/VoiceWidget.appex/Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.driptothebone.voicehub.widget', 'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '1.0.0'}))
        self.manifest = self.app / 'Contents/Resources/VoiceHub_HOME/SHA256SUMS'
        release.runtime_manifest.write_manifest(self.manifest.parent)
        self.original_manifest = self.manifest.read_text()
        self.original = (self.app / 'Contents/MacOS/VoiceApp').read_bytes()

    def run_tool(self, args):
        self.calls.append([str(a) for a in args])
        if self.fail_tool and args[0] == self.fail_tool:
            raise release.ReleaseError('fixture tool failure')
        if args[:2] == ['codesign', '--force']:
            target = Path(args[-1])
            if target.is_file():
                target.write_bytes(target.read_bytes() + b'\0fixture-signature')
        if args[0] == 'security':
            return f'  1) {IDENTITY} "Developer ID Application: Fixture Publisher ({TEAM})"\n'
        if args[:2] == ['codesign', '-d']:
            return ('flags=0x10000(runtime)\nAuthority=Developer ID Application: Fixture Publisher\n'
                    f'TeamIdentifier={"WRONG00001" if self.bad_team else TEAM}\nTimestamp=fixture secure timestamp\n')
        if args[:3] == ['xcrun', 'notarytool', 'submit']:
            return json.dumps({'status': self.notary_status, 'id': 'fixture-submission'})
        return ''

    def prepare(self, **kwargs):
        with patch.object(release, 'run', side_effect=self.run_tool):
            return release.prepare(self.app, self.output, IDENTITY, TEAM, **kwargs)

    def test_default_stages_copy_signs_all_macho_preserves_input_no_upload(self):
        self.prepare()
        self.assertEqual((self.app / 'Contents/MacOS/VoiceApp').read_bytes(), self.original)
        self.assertEqual(self.manifest.read_text(), self.original_manifest)
        self.assertTrue(self.output.is_dir())
        self.assertFalse(any(c[0] == 'xcrun' for c in self.calls))
        signing = [c for c in self.calls if c[:2] == ['codesign', '--force']]
        self.assertGreaterEqual(len(signing), 8)
        self.assertTrue(all('--timestamp' in c and '--options' in c and 'runtime' in c for c in signing))
        self.assertFalse(any('--deep' in c for c in signing))
        self.assertTrue(all(c.index('--sign') < c.index('--options')
                            and c.index('--sign') < c.index('--timestamp') for c in signing))
        requirements = [c[c.index('-R') + 1] for c in self.calls if c[0] == 'codesign' and '-R' in c]
        self.assertTrue(requirements)
        self.assertTrue(all(text.startswith('=') and 'anchor apple generic' in text and '1.2.840.113635.100.6.1.13' in text
                            and IDENTITY in text and TEAM in text for text in requirements))
        self.assertEqual(Path(signing[-1][-1]).name, 'Voice Hub.app')
        widget = next(c for c in signing if c[-1].endswith('VoiceWidget.appex'))
        self.assertIn('--entitlements', widget)
        runtime = self.output / 'Contents/Resources/VoiceHub_HOME'
        release.runtime_manifest.verify_manifest(runtime)

    def test_identity_missing_wrong_team_and_adhoc_rejected_before_staging(self):
        for identity, team in (('', TEAM), ('-', TEAM), (IDENTITY, 'SHORT')):
            with self.subTest(identity=identity, team=team), patch.object(release, 'run', side_effect=self.run_tool):
                with self.assertRaises(release.ReleaseError):
                    release.prepare(self.app, self.output, identity, team)
            self.assertFalse(self.output.exists())

    def test_wrong_identity_certificate_and_ambiguous_identity_rejected(self):
        for identities in (f'{IDENTITY} "Apple Development: Fixture ({TEAM})"',
                           f'{IDENTITY} "Developer ID Application: Fixture (WRONG00001)"',
                           (f'{IDENTITY} "Developer ID Application: Fixture ({TEAM})"\n' * 2)):
            with self.subTest(identities=identities), patch.object(release, 'run', return_value=identities):
                with self.assertRaises(release.ReleaseError):
                    release.preflight(IDENTITY, TEAM)

    def test_signed_team_mismatch_leaves_no_candidate(self):
        self.bad_team = True
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        self.assertFalse(self.output.exists())

    def test_missing_runtime_component_and_untrusted_symlink_refused(self):
        component = self.app / 'Contents/Resources/VoiceHub_HOME/bin/ffmpeg'
        component.unlink()
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        component.symlink_to(self.app / 'Contents/MacOS/VoiceApp')
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        self.assertFalse(self.output.exists())

    def test_existing_output_and_overlapping_paths_refused(self):
        self.output.mkdir(parents=True)
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        self.assertTrue(self.output.exists())
        with self.assertRaises(release.ReleaseError):
            release.validate_paths(self.app, self.app / 'nested.app')
        with self.assertRaises(release.ReleaseError):
            release.validate_paths(Path('/Applications/Fixture.app'), self.root / 'new.app')
        for parent in ('applications', '.TIC-TOOLS-BUILDS', 'Unrelated.APP'):
            with self.subTest(parent=parent), self.assertRaises(release.ReleaseError):
                release.validate_paths(self.app, self.root / parent / 'new.app')

    def test_signing_failure_does_not_modify_input_or_leave_output(self):
        self.fail_tool = 'codesign'
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        self.assertFalse(self.output.exists())
        self.assertEqual((self.app / 'Contents/MacOS/VoiceApp').read_bytes(), self.original)

    def test_submit_requires_profile_and_accepted_status_before_staple(self):
        with self.assertRaises(release.ReleaseError):
            self.prepare(submit=True)
        self.notary_status = 'Invalid'
        with self.assertRaises(release.ReleaseError):
            self.prepare(submit=True, profile='fixture-notary')
        self.assertFalse(any(c[:3] == ['xcrun', 'stapler', 'staple'] for c in self.calls))
        self.assertFalse(self.output.exists())

    def test_accepted_submission_staples_validates_and_checks_gatekeeper(self):
        self.prepare(submit=True, profile='fixture-notary')
        self.assertTrue(any(c[:3] == ['xcrun', 'stapler', 'staple'] for c in self.calls))
        self.assertTrue(any(c[:3] == ['xcrun', 'stapler', 'validate'] for c in self.calls))
        self.assertTrue(any(c[0] == 'spctl' for c in self.calls))

    def test_stapling_failure_does_not_publish_candidate(self):
        original = self.run_tool
        def tool(args):
            if args[:3] == ['xcrun', 'stapler', 'staple']:
                raise release.ReleaseError('fixture staple failure')
            return original(args)
        with patch.object(release, 'run', side_effect=tool):
            with self.assertRaises(release.ReleaseError):
                release.prepare(self.app, self.output, IDENTITY, TEAM, submit=True, profile='fixture-notary')
        self.assertFalse(self.output.exists())

    def test_storage_refusal_stops_before_signing_and_staging(self):
        self.storage_guard.side_effect = RuntimeError('fixture storage refusal')
        with self.assertRaises(RuntimeError):
            self.prepare()
        self.assertFalse(any(c[0] == 'codesign' for c in self.calls))
        self.assertFalse(self.output.exists())
        self.assertEqual(self.storage_guard.call_args.kwargs['reserve_gib'], 4)

    def test_managed_fingerprint_and_declared_stage_are_complete(self):
        config = json.loads((SCRIPT.parent / 'bounded-build.json').read_text())
        self.assertEqual(config['reserve_gib'], 8)
        self.assertIn('VoiceHub/dist/developer-id', config['scratch'])
        for name in ('VOICEHUB_DISTRIBUTION_MODE', 'VOICEHUB_DEVELOPER_ID',
                     'VOICEHUB_DEVELOPER_TEAM_ID', 'VOICEHUB_NOTARIZE', 'VOICEHUB_NOTARY_PROFILE'):
            self.assertIn(name, config['environment'])

    def test_toolchain_probe_names_the_macos_sdk(self):
        # Bare `xcrun --show-sdk-version` resolves the Command Line Tools SDK,
        # which current Xcode refuses, so the managed build stops before it starts.
        config = json.loads((SCRIPT.parent / 'bounded-build.json').read_text())
        xcrun = [argv for argv in config['toolchain'] if argv[0] == 'xcrun']
        self.assertEqual(xcrun, [['xcrun', '--sdk', 'macosx', '--show-sdk-version']])

    def managed_release_fixture(self, name):
        """Copy managed-release.sh into a throwaway repo whose tools only record calls.

        The script works relative to its own folder, so the copy never sees the real
        checkout's VoiceHub/dist (a real Developer ID build leaves a stage there) and
        the recorders on PATH stand in for security, codesign, xcrun and hdiutil, so
        no keychain or signing identity of the machine running the test is consulted.
        """
        import shutil
        repo = self.root / name
        (repo / 'scripts').mkdir(parents=True)
        (repo / 'VoiceHub').mkdir()
        (repo / 'bin').mkdir()
        shutil.copy2(SCRIPT.parent / 'managed-release.sh', repo / 'scripts/managed-release.sh')
        log = repo / 'calls.log'
        shell_recorder = '#!/bin/sh\nprintf \'%s %s\\n\' "$(basename "$0")" "$*" >> "$FIXTURE_LOG"\nexit 97\n'
        python_recorder = ('import os, sys\n'
                           'with open(os.environ["FIXTURE_LOG"], "a") as log:\n'
                           '    log.write(" ".join(["developer_id_release.py"] + sys.argv[1:]) + "\\n")\n'
                           'sys.exit(97)\n')
        (repo / 'scripts/developer_id_release.py').write_text(python_recorder)
        for tool in ('VoiceHub/build.sh', 'VoiceHub/make-dmg.sh',
                     'bin/security', 'bin/codesign', 'bin/xcrun', 'bin/hdiutil'):
            target = repo / tool
            target.write_text(shell_recorder)
            target.chmod(0o755)
        return repo, log

    def run_managed_release(self, repo, log, **variables):
        import os
        import subprocess
        environment = {'PATH': str(repo / 'bin') + ':' + os.environ['PATH'], 'HOME': str(self.root),
                       'TMPDIR': str(self.root), 'FIXTURE_LOG': str(log),
                       'VOICEHUB_DISTRIBUTION_MODE': 'developer-id', **variables}
        return subprocess.run(['/bin/bash', str(repo / 'scripts/managed-release.sh')],
                              env=environment, capture_output=True, text=True)

    def test_managed_mode_missing_identity_stops_before_build(self):
        cases = {'empty': {'VOICEHUB_DEVELOPER_ID': '', 'VOICEHUB_DEVELOPER_TEAM_ID': TEAM},
                 'unset': {'VOICEHUB_DEVELOPER_TEAM_ID': TEAM}}
        for label, variables in cases.items():
            for existing_stage in (False, True):
                with self.subTest(identity=label, existing_stage=existing_stage):
                    repo, log = self.managed_release_fixture(f'{label}-{existing_stage}')
                    stage = repo / 'VoiceHub/dist/developer-id'
                    if existing_stage:
                        # What a machine that already made a real Developer ID build has.
                        stage.mkdir(parents=True)
                        (stage / 'kept.txt').write_text('earlier stage')
                    result = self.run_managed_release(repo, log, **variables)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('select the exact Developer ID certificate', result.stderr)
                    self.assertFalse(log.exists(), 'no identity check, keychain query or build may run')
                    if existing_stage:
                        self.assertEqual(sorted(p.name for p in stage.iterdir()), ['kept.txt'])
                        self.assertEqual((stage / 'kept.txt').read_text(), 'earlier stage')
                    else:
                        self.assertFalse((repo / 'VoiceHub/dist').exists())

    def test_managed_mode_missing_team_stops_before_build(self):
        repo, log = self.managed_release_fixture('missing-team')
        result = self.run_managed_release(repo, log, VOICEHUB_DEVELOPER_ID=IDENTITY)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('select the Apple team identifier', result.stderr)
        self.assertFalse(log.exists())
        self.assertFalse((repo / 'VoiceHub/dist').exists())

    def test_managed_mode_identity_check_runs_before_build(self):
        repo, log = self.managed_release_fixture('check-first')
        result = self.run_managed_release(repo, log, VOICEHUB_DEVELOPER_ID=IDENTITY,
                                          VOICEHUB_DEVELOPER_TEAM_ID=TEAM)
        self.assertEqual(result.returncode, 97, result.stderr)
        self.assertEqual(log.read_text().splitlines(),
                         [f'developer_id_release.py check --identity {IDENTITY} --team-id {TEAM}'])
        self.assertFalse((repo / 'VoiceHub/dist').exists())

    def test_managed_local_mode_cannot_inherit_package_substitution(self):
        import os
        import subprocess
        bin_dir = self.root / 'fake-bin'
        bin_dir.mkdir()
        shell = bin_dir / 'bash'
        shell.write_text('#!/bin/sh\nprintf "%s\\n" "${VOICEHUB_PACKAGE_APP-unset}|${VOICEHUB_PACKAGE_OUTPUT_DIR-unset}|$*" >> "$FIXTURE_LOG"\n')
        shell.chmod(0o755)
        log = self.root / 'calls.log'
        environment = {'PATH': str(bin_dir) + ':/usr/bin:/bin', 'HOME': str(self.root),
                       'TMPDIR': str(self.root), 'VOICEHUB_DISTRIBUTION_MODE': 'local',
                       'VOICEHUB_PACKAGE_APP': 'wrong-input.app', 'VOICEHUB_PACKAGE_OUTPUT_DIR': 'wrong-output',
                       'FIXTURE_LOG': str(log)}
        result = subprocess.run(['/bin/bash', str(SCRIPT.parent / 'managed-release.sh')],
                                env=environment, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(log.read_text().splitlines(), ['unset|unset|VoiceHub/build.sh --embed',
                                                       'unset|unset|VoiceHub/make-dmg.sh'])

    def test_runtime_tamper_rejected_before_security_or_signing(self):
        component = self.app / 'Contents/Resources/VoiceHub_HOME/bin/ffmpeg'
        component.write_bytes(component.read_bytes() + b'tampered')
        with self.assertRaises(release.ReleaseError):
            self.prepare()
        self.assertFalse(self.calls)
        self.assertFalse(self.output.exists())

    def test_manifest_is_refreshed_for_signed_staged_runtime_only(self):
        self.prepare()
        output_runtime = self.output / 'Contents/Resources/VoiceHub_HOME'
        self.assertNotEqual((output_runtime / 'SHA256SUMS').read_text(), self.original_manifest)
        self.assertEqual(self.manifest.read_text(), self.original_manifest)
        release.runtime_manifest.verify_manifest(output_runtime)

    def test_dmg_no_submit_and_existing_output_are_refused(self):
        source = self.root / 'input.dmg'
        output = self.root / 'output.dmg'
        source.write_bytes(b'fixture disk image')
        with patch.object(release, 'run', side_effect=self.run_tool):
            with self.assertRaises(release.ReleaseError):
                release.notarize_dmg(source, output, 'fixture-notary', IDENTITY, TEAM)
            output.write_bytes(b'keep-existing')
            with self.assertRaises(release.ReleaseError):
                release.notarize_dmg(source, output, 'fixture-notary', IDENTITY, TEAM, submit=True)
        self.assertEqual(output.read_bytes(), b'keep-existing')
        self.assertFalse(self.calls)

    def test_dmg_protected_ancestry_refused_before_signing(self):
        source = self.root / 'input.dmg'
        source.write_bytes(b'fixture disk image')
        for parent in ('applications', '.TIC-TOOLS-BUILDS', 'Unrelated.APP'):
            with self.subTest(parent=parent), patch.object(release, 'run', side_effect=self.run_tool):
                with self.assertRaises(release.ReleaseError):
                    release.notarize_dmg(source, self.root / parent / 'new.dmg',
                                         'fixture-notary', IDENTITY, TEAM, submit=True)
        self.assertFalse(self.calls)

    def test_dmg_explicit_submission_signs_staples_new_copy(self):
        source = self.root / 'input.dmg'
        output = self.root / 'output.dmg'
        source.write_bytes(b'fixture disk image')
        with patch.object(release, 'run', side_effect=self.run_tool):
            release.notarize_dmg(source, output, 'fixture-notary', IDENTITY, TEAM, submit=True)
        self.assertEqual(source.read_bytes(), b'fixture disk image')
        self.assertTrue(output.exists())
        self.assertTrue(any(c[:3] == ['xcrun', 'stapler', 'validate'] for c in self.calls))
        signs = [c for c in self.calls if c[0] == 'codesign' and '--sign' in c]
        self.assertTrue(signs)
        self.assertTrue(all(c.index('--sign') < c.index('--timestamp') and '--options' not in c for c in signs))

    def test_missing_timestamp_runtime_or_wrong_authority_rejected(self):
        valid = f'flags=0x10000(runtime)\nAuthority=Developer ID Application: Fixture\nTeamIdentifier={TEAM}\nTimestamp=fixture\n'
        for text in (valid.replace('Timestamp=fixture', 'Signed Time=fixture'),
                     valid.replace('(runtime)', '(none)'),
                     valid.replace('Developer ID Application:', 'Apple Development:')):
            with self.subTest(text=text), patch.object(release, 'run', return_value=text):
                with self.assertRaises(release.ReleaseError):
                    release.verify_signature(self.app, TEAM)


if __name__ == '__main__':
    unittest.main()
