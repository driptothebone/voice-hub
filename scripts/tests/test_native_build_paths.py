"""Bounded real compiler fixtures; no upstream download, app launch or models."""
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('native_build_paths', ROOT / 'scripts/native_build_paths.py')
assert SPEC and SPEC.loader
PATHS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PATHS)


@unittest.skipUnless(shutil.which('clang') and shutil.which('cmake'), 'clang and cmake required')
class NativeBuildPathTests(unittest.TestCase):
    def test_real_cmake_file_and_debug_paths_with_spaces(self):
        with tempfile.TemporaryDirectory(prefix='native-path-test-') as temporary:
            private = Path(temporary).resolve() / 'private owner with spaces'
            private.mkdir()
            for extension, language in [('c', 'C'), ('cpp', 'CXX'), ('m', 'OBJC')]:
                with self.subTest(language=language):
                    source = private / ('fixture.' + extension)
                    source.write_text('#include <stdio.h>\nint main(void) { puts(__FILE__); return 0; }\n')
                    # Negative control demonstrates the intentionally private root leaks.
                    plain = private / ('plain-' + extension)
                    subprocess.run(['clang', str(source), '-o', str(plain)], check=True, capture_output=True)
                    self.assertIn(str(private).encode(), plain.read_bytes())
                    (private / 'CMakeLists.txt').write_text(
                        f'cmake_minimum_required(VERSION 3.16)\nproject(paths LANGUAGES {language})\n'
                        f'add_executable(fixture fixture.{extension})\n')
                    build = private / ('build-' + extension)
                    flags = PATHS.cmake_flags(private)
                    subprocess.run(['cmake', '-S', str(private), '-B', str(build),
                                    '-DCMAKE_BUILD_TYPE=Release', f'-DCMAKE_{language}_FLAGS={flags}'],
                                   check=True, capture_output=True)
                    subprocess.run(['cmake', '--build', str(build), '-j', '1'], check=True, capture_output=True)
                    binary = build / 'fixture'
                    self.assertNotIn(str(private).encode(), binary.read_bytes())
                    output = subprocess.check_output([str(binary)], text=True)
                    self.assertEqual(output.strip(), 'native-build/' + source.name)

    def test_generated_ffmpeg_metadata_is_compiled_without_private_root(self):
        with tempfile.TemporaryDirectory(prefix='native-metadata-test-') as temporary:
            private = Path(temporary).resolve() / 'private owner with spaces'
            private.mkdir()
            header = private / 'config.h'
            config = (f"--prefix='{private}/prefix/ff' --pkg-config='{private}/shim/pkg-config' "
                      '--datadir=share/ffmpeg --disable-gpl --disable-nonfree '
                      '--disable-version3 --enable-shared --enable-libmp3lame')
            header.write_text('#define FFMPEG_CONFIGURATION ' + json.dumps(config) + '\n'
                              '#define FFMPEG_DATADIR "share/ffmpeg"\n')
            normalized = PATHS.normalize_ffmpeg_config(header, private)
            self.assertNotIn(str(private), normalized)
            self.assertIn('--disable-gpl', normalized)
            self.assertIn('--enable-libmp3lame', normalized)
            self.assertIn('<build>/prefix/ff', normalized)
            receipt = json.loads((private / 'ffmpeg-config-provenance.json').read_text())
            self.assertEqual(receipt['original_configuration'], config)
            source = private / 'metadata.c'
            source.write_text('#include <stdio.h>\n#include "config.h"\n'
                              'int main(void) { puts(FFMPEG_CONFIGURATION); puts(FFMPEG_DATADIR); return 0; }\n')
            binary = private / 'metadata'
            subprocess.run(['clang', *PATHS.compiler_flags(private), str(source), '-o', str(binary)],
                           check=True, capture_output=True)
            self.assertNotIn(str(private).encode(), binary.read_bytes())
            self.assertNotIn(str(private), header.read_text())
            self.assertEqual(subprocess.check_output([str(binary)], text=True), normalized + '\nshare/ffmpeg\n')

    def test_unexpected_generated_header_fails_closed(self):
        with tempfile.TemporaryDirectory() as temporary:
            header = Path(temporary) / 'config.h'
            for text in ['#define OTHER 1\n', '#define FFMPEG_CONFIGURATION "a"\n' * 2]:
                header.write_text(text)
                with self.assertRaisesRegex(ValueError, 'exactly one'):
                    PATHS.normalize_ffmpeg_config(header, temporary)
                self.assertEqual(header.read_text(), text)

    def test_builders_and_source_kit_use_tracked_helper(self):
        ffmpeg = (ROOT / 'scripts/build-lgpl-ffmpeg.sh').read_text()
        whisper = (ROOT / 'scripts/build-whisper-macos.sh').read_text()
        self.assertIn('--datadir=share/ffmpeg', ffmpeg)
        self.assertLess(ffmpeg.index('ffmpeg-config "$WORK" config.h'), ffmpeg.index('echo "==> compiling"'))
        for language in ['C', 'CXX', 'OBJC', 'OBJCXX']:
            self.assertIn(f'-DCMAKE_{language}_FLAGS=$PREFIX_FLAGS', whisper)
        self.assertIn('native_build_paths.py', (ROOT / 'scripts/fetch-corresponding-source.sh').read_text())
        self.assertIn('scripts/native_build_paths.py', (ROOT / 'scripts/public-source-allowlist.txt').read_text())


if __name__ == '__main__':
    unittest.main()
