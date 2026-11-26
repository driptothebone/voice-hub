#!/usr/bin/env python3
"""Source-linked SettingsPaneModel responsiveness probe (no application launch).

Run serialized under storage_guard.py --reserve-gib 4 --run python3 THIS --output SCRATCH.
The complete production SettingsPaneModel and storage counter are compiled;
only Services device I/O, access-log I/O and the default storage path are synthetic.
Native CoreAudio listener registration is read-only/process-local, never capture.
0 = responsive, 1 = measured assertion RED, 2 = invalid fixture/compile failure.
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
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    output = args.output.expanduser().resolve()
    scratch = Path(os.environ['TMPDIR']).resolve()
    if scratch not in output.parents or output == root or root in output.parents:
        parser.error('output must be an approved scratch task subdirectory outside source')
    output.mkdir(parents=True, exist_ok=True)
    core = root / 'VoiceHub/Sources/VoiceCore'
    model = core / 'SettingsPaneModel.swift'
    storage = core / 'TranscriptHistory.swift'
    fixture = root / 'scripts/fixtures/SettingsOpenResponsiveness.swift'
    combined = output / 'SettingsOpenResponsiveness.swift'
    combined.write_text(fixture.read_text() + '\n// Complete verbatim production SettingsPaneModel follows.\n' + model.read_text())
    manifest = {'sources': {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
                            for p in [model, storage, fixture, Path(__file__).resolve()]},
                'scope': 'complete production settings model with slow synthetic external device reads; not installed UI or hardware incident',
                'status': 'compiling'}
    manifest_path = output / 'manifest.json'
    def save():
        manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    env = {k: v for k, v in os.environ.items() if not k.startswith('VOICEHUB_')}
    home = output / 'home'
    home.mkdir(exist_ok=True)
    data = output / 'data'
    data.mkdir(exist_ok=True)
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(output),
               CLANG_MODULE_CACHE_PATH=str(output / 'module-cache'),
               SWIFT_MODULECACHE_PATH=str(output / 'module-cache'))
    binary = output / 'SettingsOpenResponsiveness'
    command = ['/usr/bin/swiftc', '-swift-version', '5', '-parse-as-library', str(storage), str(combined), '-o', str(binary)]
    manifest['compile_command'] = command
    save()
    with (output / 'build.log').open('w') as log:
        built = subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=180)
    if built.returncode:
        manifest.update(status='compile-failed', compile_exit=built.returncode)
        save()
        print('Compile failed; NOT an assertion RED. See build.log.', file=sys.stderr)
        return 2
    report = output / 'native-result.json'
    if report.exists():
        parser.error('use a new output directory; do not accept a stale native result')
    with (output / 'native.log').open('w') as log:
        ran = subprocess.run([str(binary), str(data), str(report)], env=env, stdout=log, stderr=subprocess.STDOUT, timeout=20)
    result = json.loads(report.read_text()) if report.exists() else {}
    valid = result.get('valid') is True
    expected = 0 if result.get('all_responsive') is True else 1
    code = expected if valid and ran.returncode == expected else 2
    manifest.update(status='native-finished' if valid else 'native-invalid', native_exit=ran.returncode,
                    probe_exit=code, result=result)
    save()
    print(json.dumps(manifest, indent=2))
    return code


if __name__ == '__main__':
    raise SystemExit(main())
