#!/usr/bin/env python3
"""Producer-side path normalization; never edits a compiled binary."""
import argparse
import ast
import hashlib
import json
from pathlib import Path
import shlex


def compiler_flags(root):
    root = str(Path(root).resolve())
    return [f"-ffile-prefix-map={root}=native-build",
            f"-fdebug-prefix-map={root}=native-build"]


def cmake_flags(root):
    # CMake's flag parser accepts double quotes, not POSIX single quotes.
    return ' '.join(json.dumps(flag) for flag in compiler_flags(root))


def normalize_ffmpeg_config(header, root):
    header, root = Path(header), Path(root).resolve()
    text = header.read_text()
    prefix = '#define FFMPEG_CONFIGURATION '
    lines = text.splitlines(keepends=True)
    indexes = [i for i, line in enumerate(lines) if line.startswith(prefix)]
    if len(indexes) != 1:
        raise ValueError("expected exactly one generated FFMPEG_CONFIGURATION")
    i = indexes[0]
    original = ast.literal_eval(lines[i][len(prefix):].strip())
    # Only generated configure display metadata, not executable code/options.
    # config.mak retains the real installation/linking paths for make install.
    normalized = original.replace(str(root), '<build>')
    (root / 'ffmpeg-config-provenance.json').write_text(json.dumps({
        'original_configuration': original, 'display_configuration': normalized,
        'original_header_sha256': hashlib.sha256(text.encode()).hexdigest(),
        'build_root': str(root)}, indent=2) + '\n')
    lines[i] = prefix + json.dumps(normalized) + '\n'
    header.write_text(''.join(lines))
    return normalized


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['flags', 'cmake-flags', 'ffmpeg-config', 'provenance'])
    parser.add_argument('root')
    parser.add_argument('header', nargs='?')
    args = parser.parse_args()
    if args.action == 'flags':
        print(shlex.join(compiler_flags(args.root)))
    elif args.action == 'cmake-flags':
        print(cmake_flags(args.root))
    elif args.action == 'ffmpeg-config':
        if not args.header:
            parser.error('ffmpeg-config requires a generated header')
        normalize_ffmpeg_config(args.header, args.root)
    else:
        import os
        root = Path(args.root).resolve()
        (root / 'BUILD-PROVENANCE.json').write_text(json.dumps({
            'build_root': str(root), 'compiler_prefix_flags': compiler_flags(root),
            'environment': {k: os.environ.get(k) for k in (
                'CC', 'CFLAGS', 'CPPFLAGS', 'LDFLAGS', 'SDKROOT',
                'MACOSX_DEPLOYMENT_TARGET')}}, indent=2) + '\n')


if __name__ == '__main__':
    main()
