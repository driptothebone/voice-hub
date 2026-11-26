#!/usr/bin/env python3
"""Stage a NEW Developer ID candidate. No upload without --submit.

The input is never re-signed, installed or launched. Real signing/notarization
requires separately authorized local credentials; tests inject a fake runner.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location('runtime_manifest', ROOT / 'VoiceHub/build/verify_runtime_manifest.py')
assert _spec is not None and _spec.loader is not None
runtime_manifest = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(runtime_manifest)
_guard_spec = importlib.util.spec_from_file_location('distribution_storage', ROOT / 'scripts/bounded_build.py')
assert _guard_spec is not None and _guard_spec.loader is not None
_distribution_storage = importlib.util.module_from_spec(_guard_spec)
_guard_spec.loader.exec_module(_distribution_storage)
storage_guard = _distribution_storage.guard
MACHO = {b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xce',
         b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca', b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca'}
REQUIRED = ('Contents/MacOS/VoiceApp', 'Contents/MacOS/voice-hub',
            'Contents/PlugIns/VoiceWidget.appex/Contents/MacOS/VoiceWidget',
            'Contents/Resources/VoiceHub_HOME/bin/ffmpeg',
            'Contents/Resources/VoiceHub_HOME/bin/ffprobe',
            'Contents/Resources/VoiceHub_HOME/bin/whisper-real',
            'Contents/Resources/VoiceHub_HOME/python/bin/python3')


class ReleaseError(RuntimeError):
    pass


def run(args):
    result = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if result.returncode:
        # No credential profile, publisher name or Apple response dump in errors.
        raise ReleaseError(f'{Path(str(args[0])).name} failed (exit {result.returncode})')
    return result.stdout + result.stderr


def preflight(identity, team):
    if not identity or not (re.fullmatch(r'[0-9A-Fa-f]{40}', identity) or identity.startswith('Developer ID Application: ')):
        raise ReleaseError('Select an explicit Developer ID Application certificate name or SHA-1')
    if not re.fullmatch(r'[A-Z0-9]{10}', team or ''):
        raise ReleaseError('An explicit ten-character Apple team identifier is required')
    found = []
    for fingerprint, name in re.findall(r'([0-9A-Fa-f]{40})\s+"([^"]+)"', run(['security', 'find-identity', '-v', '-p', 'codesigning'])):
        if fingerprint.casefold() == identity.casefold() or name == identity:
            found.append((fingerprint, name))
    if len(found) != 1 or not found[0][1].startswith('Developer ID Application: ') or not found[0][1].endswith(f'({team})'):
        raise ReleaseError('Selected valid Developer ID identity/team is missing or ambiguous; no fallback')
    return found[0][0]


def validate_paths(source, output):
    source, output = Path(source), Path(output)
    if source.is_symlink() or output.is_symlink() or output.exists():
        raise ReleaseError('Input must not be a symlink and output must be NEW')
    source, output = source.resolve(), output.resolve()
    for path in (source, output):
        if any(part.casefold() in {'applications', '.tic-tools-builds'} for part in path.parts):
            raise ReleaseError('Installed/registered application paths are forbidden')
    if source == output or source in output.parents or output in source.parents:
        raise ReleaseError('Input/output must not overlap')
    if any(parent.suffix.casefold() == '.app' for parent in output.parents):
        raise ReleaseError('Output must not be inside another application')
    if source.suffix != '.app' or output.suffix != '.app' or not source.is_dir():
        raise ReleaseError('Input/output must be app bundle paths')
    return source, output


def macho(path):
    if not path.is_file() or path.is_symlink():
        return False
    with path.open('rb') as stream:
        return stream.read(4) in MACHO


def validate_app(app):
    for path in app.rglob('*'):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ReleaseError('Candidate must contain only materialized regular files/directories')
    info = app / 'Contents/Info.plist'
    try:
        bundle = plistlib.loads(info.read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise ReleaseError('Missing/invalid candidate Info.plist') from error
    if bundle.get('CFBundleIdentifier') != 'com.driptothebone.voicehub':
        raise ReleaseError('Unexpected application identifier')
    widget = app / 'Contents/PlugIns/VoiceWidget.appex'
    try:
        widget_info = plistlib.loads((widget / 'Contents/Info.plist').read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise ReleaseError('Missing/invalid widget metadata') from error
    if widget_info.get('CFBundleIdentifier') != bundle['CFBundleIdentifier'] + '.widget':
        raise ReleaseError('Unexpected widget identifier')
    for key in ('CFBundleShortVersionString', 'CFBundleVersion'):
        if not bundle.get(key) or widget_info.get(key) != bundle[key]:
            raise ReleaseError('App/widget release versions must match')
    for path in app.rglob('*.appex'):
        if path != widget:
            raise ReleaseError('Unreviewed nested extension')
    for relative in REQUIRED:
        if not macho(app / relative):
            raise ReleaseError(f'Missing/non-Mach-O required component: {relative}')
    runtime = app / 'Contents/Resources/VoiceHub_HOME'
    if not (runtime / 'SHA256SUMS').is_file():
        raise ReleaseError('Runtime manifest is required')
    return runtime


def verify_signature(path, team, runtime=True, fingerprint=None):
    requirement = ('=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                   f'and certificate leaf[subject.OU] = "{team}"')
    if fingerprint:
        requirement += f' and certificate leaf = H"{fingerprint}"'
    run(['codesign', '--verify', '--strict', '--all-architectures', '-R', requirement, str(path)])
    details = run(['codesign', '-d', '--verbose=4', str(path)])
    if not re.search(r'^Authority=Developer ID Application:', details, re.M):
        raise ReleaseError('Component is not Developer ID Application signed')
    if not re.search(r'^TeamIdentifier=' + re.escape(team) + r'\s*$', details, re.M):
        raise ReleaseError('Component signer team does not match')
    if not re.search(r'^Timestamp=\S', details, re.M):
        raise ReleaseError('Component lacks secure signing timestamp')
    if runtime and not re.search(r'^.*flags=.*\bruntime\b', details, re.M):
        raise ReleaseError('Component lacks hardened runtime signing flag')


def notarize(artifact, profile):
    if not profile or any(c in profile for c in '\r\n\0'):
        raise ReleaseError('An explicit locally stored notary credential profile is required')
    raw = run(['xcrun', 'notarytool', 'submit', str(artifact), '--keychain-profile', profile,
               '--wait', '--output-format', 'json'])
    try:
        response = json.loads(raw)
    except (ValueError, TypeError) as error:
        raise ReleaseError('Notary service returned invalid JSON') from error
    if response.get('status') != 'Accepted' or not response.get('id'):
        raise ReleaseError('Notary service did not accept the artifact; no stapling performed')


def staple(path):
    run(['xcrun', 'stapler', 'staple', str(path)])
    run(['xcrun', 'stapler', 'validate', str(path)])


def reserve_stage(source, output):
    # Reserve for a new copy plus a possible submission ZIP on the actual output
    # filesystem. Full native builds retain their separate configured 8 GiB guard.
    size = source.stat().st_size if source.is_file() else sum(p.stat().st_size for p in source.rglob('*') if p.is_file())
    reserve = max(4, (size * 2 + 2**30 - 1) // 2**30 + 1)
    parent = output.parent
    while not parent.exists():
        parent = parent.parent
    storage_guard(parent, reserve_gib=reserve)


def prepare(source, output, identity, team, submit=False, profile=None):
    source, output = validate_paths(source, output)
    input_runtime = validate_app(source)
    try:
        runtime_manifest.verify_manifest(input_runtime)
    except SystemExit as error:
        raise ReleaseError('Input runtime manifest must verify before signing') from error
    if submit and not profile:
        raise ReleaseError('--submit requires a locally stored credential profile')
    fingerprint = preflight(identity, team)
    reserve_stage(source, output)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.voicehub-developer-id-', dir=output.parent) as directory:
        work = Path(directory)
        staged = work / output.name
        shutil.copytree(source, staged)
        runtime = validate_app(staged)
        runtime_manifest.verify_manifest(runtime)
        run(['codesign', '--verify', '--strict', str(staged)])
        widget = staged / 'Contents/PlugIns/VoiceWidget.appex'
        excluded = {staged / 'Contents/MacOS/VoiceApp', widget / 'Contents/MacOS/VoiceWidget'}
        signed = []
        def sign(path, entitlements=None):
            args = ['codesign', '--force', '--sign', fingerprint, '--timestamp', '--options', 'runtime']
            if entitlements:
                args += ['--entitlements', str(entitlements)]
            run(args + [str(path)])
            verify_signature(path, team, fingerprint=fingerprint)
            signed.append(path)
        # Discover by Mach-O magic, not filename extensions: Python extension
        # modules and all native executables/libraries must share the publisher.
        for path in sorted(staged.rglob('*'), key=lambda p: (-len(p.parts), str(p))):
            if path not in excluded and macho(path):
                sign(path)
        # Framework/container seals follow their internal Mach-O signatures.
        for path in sorted(staged.rglob('*'), key=lambda p: (-len(p.parts), str(p))):
            if path.is_dir() and path.suffix in {'.framework', '.xpc', '.app'}:
                sign(path)
        sign(widget, ROOT / 'VoiceHub/Xcode/VoiceWidget.entitlements')
        # Runtime bytes changed legitimately through signing. Preserve the input
        # manifest; write/verify only the staged runtime BEFORE the outer seal.
        runtime_manifest.write_manifest(runtime)
        runtime_manifest.verify_manifest(runtime)
        main_entitlements = work / 'main-entitlements.plist'
        main_entitlements.write_bytes(plistlib.dumps({'com.apple.security.device.audio-input': True}))
        sign(staged, main_entitlements)
        run(['codesign', '--verify', '--deep', '--strict', str(staged)])
        for path in signed:
            verify_signature(path, team, fingerprint=fingerprint)
        if submit:
            archive = work / 'submission.zip'
            run(['ditto', '-c', '-k', '--keepParent', str(staged), str(archive)])
            notarize(archive, profile)
            staple(staged)
            run(['spctl', '--assess', '--type', 'execute', str(staged)])
        # No overwrite of a concurrently created output, including dangling links.
        if output.exists() or output.is_symlink():
            raise ReleaseError('Output appeared while preparing; refusing replacement')
        os.rename(staged, output)
    return output


def notarize_dmg(source, output, profile, identity, team, submit=False):
    source, output = Path(source), Path(output)
    if source.is_symlink() or output.is_symlink():
        raise ReleaseError('DMG symlinks are forbidden')
    source, output = source.resolve(), output.resolve()
    if not submit:
        raise ReleaseError('DMG submission requires explicit --submit')
    if source.suffix != '.dmg' or output.suffix != '.dmg' or not source.is_file():
        raise ReleaseError('DMG input must exist and output must be a DMG')
    if source == output or output.exists() or output.is_symlink():
        raise ReleaseError('DMG output must be NEW, never the input')
    if any(p.casefold() in {'applications', '.tic-tools-builds'} for p in output.parts) or any(
            p.suffix.casefold() == '.app' for p in output.parents):
        raise ReleaseError('Installed/registered paths are forbidden')
    fingerprint = preflight(identity, team)
    reserve_stage(source, output)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.voicehub-notary-', dir=output.parent) as directory:
        staged = Path(directory) / output.name
        shutil.copy2(source, staged)
        run(['codesign', '--force', '--sign', fingerprint, '--timestamp', str(staged)])
        verify_signature(staged, team, runtime=False, fingerprint=fingerprint)
        notarize(staged, profile)
        staple(staged)
        run(['hdiutil', 'verify', str(staged)])
        run(['spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', str(staged)])
        if output.exists() or output.is_symlink():
            raise ReleaseError('DMG output appeared while submitting')
        os.rename(staged, output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    check = sub.add_parser('check', help='Validate explicit identity/team only; no signing or upload')
    check.add_argument('--identity', required=True)
    check.add_argument('--team-id', required=True)
    app = sub.add_parser('prepare', help='Stage/sign a NEW complete app; default no submission')
    app.add_argument('--input', type=Path, required=True)
    app.add_argument('--output', type=Path, required=True)
    app.add_argument('--identity', required=True)
    app.add_argument('--team-id', required=True)
    app.add_argument('--submit', action='store_true')
    app.add_argument('--keychain-profile')
    dmg = sub.add_parser('notarize-dmg', help='Explicitly submit a copy, staple/validate; never modify input')
    dmg.add_argument('--input', type=Path, required=True)
    dmg.add_argument('--output', type=Path, required=True)
    dmg.add_argument('--keychain-profile', required=True)
    dmg.add_argument('--identity', required=True)
    dmg.add_argument('--team-id', required=True)
    dmg.add_argument('--submit', action='store_true')
    args = parser.parse_args()
    try:
        if args.command == 'check':
            preflight(args.identity, args.team_id)
            print('Explicit Developer ID identity/team available; no signing or upload')
        elif args.command == 'prepare':
            prepare(args.input, args.output, args.identity, args.team_id, args.submit, args.keychain_profile)
            print('New candidate signed' + (' and notarized/stapled' if args.submit else '; NOT notarized (no submission requested)'))
        else:
            notarize_dmg(args.input, args.output, args.keychain_profile, args.identity, args.team_id, args.submit)
            print('New DMG notarized/stapled/validated; input unchanged')
    except (RuntimeError, OSError, SystemExit) as error:
        parser.exit(1, f'Distribution preparation failed: {error}\n')


if __name__ == '__main__':
    main()
