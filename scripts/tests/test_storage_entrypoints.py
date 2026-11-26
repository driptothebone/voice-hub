"""Prove direct entrypoints stop before invoking builders when preflight refuses."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
ENTRYPOINTS = ['VoiceHub/build.sh', 'VoiceHub/make-dmg.sh']


class EntrypointGuardTests(unittest.TestCase):
    def test_direct_entrypoints_refuse_before_build(self):
        for relative in ENTRYPOINTS:
            with self.subTest(entrypoint=relative), tempfile.TemporaryDirectory() as directory:
                root=Path(directory)
                target=root/relative
                target.parent.mkdir(parents=True,exist_ok=True)
                shutil.copy2(ROOT/relative,target)
                (root/'scripts').mkdir(exist_ok=True)
                fakebin=root/'bin'
                fakebin.mkdir()
                stub=fakebin/'python3'
                stub.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$GUARD_MARKER"\nexit 2\n')
                stub.chmod(0o755)
                marker=root/'guard-called'
                env=dict(os.environ,PATH=str(fakebin)+':'+os.environ['PATH'],GUARD_MARKER=str(marker))
                result=subprocess.run(['bash',str(target)],cwd=root,env=env,capture_output=True,text=True)
                self.assertEqual(result.returncode,2,result.stdout+result.stderr)
                self.assertIn('guard',marker.read_text())
                self.assertFalse((root/'.bounded-output').exists())
                self.assertFalse((root/'VoiceHub/dist').exists())


if __name__=='__main__':
    unittest.main()
