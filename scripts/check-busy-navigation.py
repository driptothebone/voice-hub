#!/usr/bin/env python3
"""Run actual delegate/window or recorder-write fixtures with disposable state.

Parent must serialize this with other native jobs and wrap it in
storage_guard.py --reserve-gib 4 --run (compiler is transitive).
The fixture suppresses startup/activation and orders only alpha-zero,
mouse-ignoring own windows; no real popover/pointer, microphone or worker.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--build-path', type=Path, required=True)
    parser.add_argument('--group', choices=['navigation', 'capture-write'], default='navigation')
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    scratch = Path(os.environ['TMPDIR']).resolve()
    output, build = args.output.resolve(), args.build_path.resolve()
    for path in [output, build]:
        if scratch not in path.parents or repo in path.parents:
            parser.error('output/build must be explicit scratch-task subdirectories outside source')
    output.mkdir(parents=True, exist_ok=True)
    report = output / ('navigation.json' if args.group == 'navigation' else 'capture-write.json')
    if report.exists():
        parser.error('report already exists; choose fresh output to reject stale evidence')
    home, support, models, data = [output / name for name in ['home', 'support', 'models', 'data']]
    for path in [home, support, models, data]:
        path.mkdir(mode=0o700, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith('VOICEHUB_') and k not in ['GH_TOKEN', 'GITHUB_TOKEN']}
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(output),
               VOICEHUB_APP_SUPPORT_DIR=str(support), VOICEHUB_MODELS_ROOT=str(models), VOICEHUB_HOME=str(data),
               VOICEHUB_DIAGNOSTIC_LOG=str(output / 'diagnostic.log'), VOICEHUB_PKILL='/usr/bin/true',
               VOICEHUB_RENDER_NO_LISTENER='1', VOICEHUB_NAVIGATION_FIXTURE_ROOT=str(output))
    if args.group == 'capture-write':
        env['VOICEHUB_CAPTURE_WRITE_FIXTURE_ROOT'] = str(output)
    command = ['/usr/bin/swift', 'test', '--disable-sandbox', '--package-path', str(repo / 'VoiceHub'),
               '--scratch-path', str(build), '-j', '2', '--filter',
               'BusyNavigationTests' if args.group == 'navigation' else 'EngineCaptureHealthTests']
    sources = [repo / 'VoiceHub/Sources/VoiceCore' / name for name in
               ['VoiceAppDelegate.swift', 'VoiceAppState.swift', 'SettingsPaneModel.swift', 'VoicePopover.swift']]
    sources += [repo / 'VoiceHub/Sources/VoiceCore/AudioEngineIO.swift',
                repo / 'VoiceHub/Tests/VoiceCoreTests' / ('BusyNavigationTests.swift' if args.group == 'navigation' else 'EngineCaptureHealthTests.swift'),
                Path(__file__).resolve()]
    if args.group == 'navigation':
        # The isolation guard BusyNavigationTests relies on (#71).
        sources.append(repo / 'VoiceHub/Tests/VoiceCoreTests/FixturePathIsolation.swift')
    manifest = {'command': command, 'group': args.group, 'status': 'running', 'sources':
                {str(p.relative_to(repo)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sources},
                'scope': ('actual delegate/window/content with startup and activation suppressed; display-only states, not hardware incident or actual popover interaction'
                          if args.group == 'navigation' else
                          'actual EngineRecorder callback/status with injected offline I/O; engine never started; not hardware incident')}
    path = output / 'manifest.json'
    path.write_text(json.dumps(manifest, indent=2) + '\n')
    with (output / 'native.log').open('w') as log:
        result = subprocess.run(command, cwd=repo, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=300)
    payload = json.loads(report.read_text()) if report.exists() else {}
    if args.group == 'navigation':
        rows = payload.get('rows', [])
        expected = {(theme, mode, first, created) for theme in ['standard', 'retro']
                    for mode in ['idle', 'recording', 'transcribing'] for first in [False, True] for created in [False, True]}
        observed = {(r['theme'], r['display_only_mode'], r['first_target_settings'], r['first_window']) for r in rows}
        valid = observed == expected and len(rows) == len(expected)
        if valid:
            valid = all(r['visible_alpha_zero'] and (r['first_window'] or
                        (r['window_reused'] and r['different_page_pixels'])) for r in rows)
    else:
        rows = [payload] if payload else []
        expected = {'actual-recorder-offline-write'}
        valid = payload.get('engine_started') is False and all(key in payload for key in
                ['health_read_seconds', 'frames_during_write', 'frames_after_write', 'finalized_wav_frames',
                 'write_failure_observed', 'failed_write_frames', 'responsive'])
    manifest.update(status='native-finished' if valid else 'invalid-or-incomplete', native_exit=result.returncode,
                    expected_cases=len(expected), collected_cases=len(rows), report_valid=valid)
    path.write_text(json.dumps(manifest, indent=2) + '\n')
    print(json.dumps(manifest, indent=2))
    return 0 if valid and result.returncode == 0 else 1 if valid else 2


if __name__ == '__main__':
    raise SystemExit(main())
