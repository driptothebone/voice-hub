"""Real sandbox Git/build subprocess tests; never builds/installs a product."""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('bounded', Path(__file__).resolve().parents[1] / 'bounded_build.py')
assert SPEC and SPEC.loader
m = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(m)


class BoundedBuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.repo = self.base / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Test Builder')
        self.git('config', 'user.email', 'builder@example.invalid')
        (self.repo / '.gitignore').write_text('out/\n')
        (self.repo / 'source').write_text('version one')
        (self.repo / 'builder.py').write_text(
            "from pathlib import Path\np=Path('out'); p.mkdir(exist_ok=True)\n"
            "counter=p/'count'; counter.write_text(str(int(counter.read_text())+1) if counter.exists() else '1')\n"
            "(p/'artifact').write_text(Path('source').read_text())\n")
        self.git('add', '.')
        self.git('commit', '-qm', 'sandbox build fixture')
        self.config = {'name': 'sandbox', 'command': [sys.executable, 'builder.py'],
                       'verify': [[sys.executable, '-c', 'from pathlib import Path; import sys; assert Path(sys.argv[1]).read_text()', '{artifact}']],
                       'toolchain': [[sys.executable, '--version']], 'output': 'out/artifact', 'reserve_gib': 0}
        self.manager = m.Manager(self.repo, self.config, self.base / 'registry')
        self.guard = patch.object(m, 'guard', return_value=40)
        self.guard.start(); self.addCleanup(self.guard.stop)

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], stderr=subprocess.STDOUT, text=True)

    @contextlib.contextmanager
    def locked(self):
        with self.manager.locked() as manager:
            yield manager

    def test_unchanged_inputs_reuse_real_artifact_without_builder(self):
        with self.locked() as b:
            first = b.build(); second = b.build()
        self.assertEqual(first['result'], 'BUILT')
        self.assertEqual(second['result'], 'REUSED')
        self.assertEqual((self.repo / 'out/count').read_text(), '1')

    def test_changed_inputs_build_after_owner_acceptance(self):
        with self.locked() as b:
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two')
            second = b.build()
            self.assertEqual(second['result'], 'BUILT')
            self.assertNotEqual(first['fingerprint'], second['fingerprint'])
            self.assertEqual(Path(b.state['current']['path']).read_text(), 'version one')
        self.assertEqual((self.repo / 'out/count').read_text(), '2')

    def test_current_and_candidate_protected_from_plan(self):
        with self.locked() as b:
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two'); b.build()
            plan = b.plan(); self.assertEqual(plan['items'], [])
            b.clean(plan['approval_sha256'])
            self.assertTrue(Path(b.state['current']['path']).exists())
            self.assertTrue(Path(b.state['candidate']['path']).exists())

    def test_candidate_blocks_changed_input_overwrite(self):
        with self.locked() as b:
            first = b.build(); (self.repo / 'source').write_text('new input')
            with self.assertRaisesRegex(m.Refused, 'candidate is protected'): b.build()
            self.assertEqual(Path(first['path']).read_text(), 'version one')

    def test_superseded_requires_exact_approval_and_blocks_more_builds(self):
        with self.locked() as b:
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two')
            second = b.build(); b.promote(second['fingerprint'])
            with self.assertRaisesRegex(m.Refused, 'close out'): b.build()
            plan = b.plan(); self.assertEqual(len(plan['items']), 1)
            with self.assertRaises(m.Refused): b.clean('unapproved')
            b.clean(plan['approval_sha256'])
            self.assertEqual(Path(b.state['current']['path']).read_text(), 'version two')
            self.assertFalse((b.store / 'superseded').exists())

    def test_dirty_and_untracked_source_change_identity(self):
        with self.locked() as b:
            first = b.source_identity([])
            (self.repo / 'source').write_text('dirty')
            second = b.source_identity([])
            (self.repo / 'new-source').write_text('untracked')
            third = b.source_identity([])
            self.assertEqual(len({first, second, third}), 3)

    def test_dependency_config_and_toolchain_change_identity(self):
        dep = self.base / 'dependency'; dep.write_text('lock one')
        self.config['inputs'] = [str(dep)]
        with self.locked() as b:
            first = b.source_identity([]); dep.write_text('lock two')
            second = b.source_identity([])
            b.config['configuration'] = 'other'
            third = b.source_identity([])
            b.config['toolchain'] = [[sys.executable, '-c', "print('changed toolchain')"]]
            fourth = b.source_identity([])
        self.assertEqual(len({first, second, third, fourth}), 4)

    def test_tampered_artifact_never_reused_or_deleted(self):
        with self.locked() as b:
            built = b.build(); Path(built['path']).write_text('tampered')
            with self.assertRaises(m.Refused): b.build()
            with self.assertRaises(m.Refused): b.reject(built['fingerprint'])

    def test_unknown_existing_output_never_overwritten(self):
        (self.repo / 'out').mkdir(); (self.repo / 'out/artifact').write_text('unknown')
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'unowned output'): b.build()
        self.assertEqual((self.repo / 'out/artifact').read_text(), 'unknown')

    def test_tracked_output_source_is_protected(self):
        self.config['output'] = 'source'
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'tracked/source'): b.build()

    def test_root_symlink_and_nested_symlink_refused(self):
        link = self.base / 'link'; link.symlink_to(self.repo, target_is_directory=True)
        with self.assertRaises(m.Refused): m.Manager(link, self.config, self.base/'registry2')
        tree = self.base / 'tree'; tree.mkdir(); (tree/'data').symlink_to(self.repo/'source')
        with self.assertRaises(m.Refused): m.inventory(tree)

    def test_hardlinks_and_special_files_refused(self):
        link = self.base/'hard'; os.link(self.repo/'source', link)
        with self.assertRaises(m.Refused): m.inventory(link)
        pipe = self.base/'fifo'; os.mkfifo(pipe)
        with self.assertRaises(m.Refused): m.inventory(pipe)

    def test_active_open_artifact_refused_then_safe_after_close(self):
        with self.locked() as b:
            result = b.build()
            with Path(result['path']).open():
                with self.assertRaisesRegex(m.Refused, 'open/in use'): b.reject(result['fingerprint'])
            b.reject(result['fingerprint'])
            self.assertEqual(len(b.plan()['items']), 1)

    def test_default_registry_and_lock_survive_profile_home_changes(self):
        common = self.manager.common
        with patch.dict(os.environ, {'HOME': str(self.base / 'profile-one')}):
            first = m.default_registry(common, self.config['name'])
        with patch.dict(os.environ, {'HOME': str(self.base / 'profile-two')}):
            second = m.default_registry(common, self.config['name'])
        self.assertEqual(first, second)
        self.assertEqual(first.parent, self.base / '.tic-tools-builds')
        owner = m.Manager(self.repo, self.config, first)
        other = m.Manager(self.repo, self.config, second)
        with owner.locked():
            with self.assertRaises(m.Refused):
                with other.locked(): pass

    def test_concurrent_worker_cannot_take_lock(self):
        with self.locked():
            other = m.Manager(self.repo, self.config, self.base/'registry')
            with self.assertRaisesRegex(m.Refused, 'another worker'):
                with other.locked(): pass

    def test_unknown_and_foreign_store_refused(self):
        self.manager.store.mkdir(); (self.manager.store/'foreign').write_text('keep')
        with self.assertRaisesRegex(m.Refused, 'unknown'):
            with self.locked(): pass

    def test_build_failure_is_not_cached_as_verified(self):
        self.config['verify'] = [[sys.executable, '-c', 'raise SystemExit(9)']]
        with self.locked() as b:
            with self.assertRaises(subprocess.CalledProcessError): b.build()
            self.assertNotIn('candidate', b.state)
            self.assertIn('failed', b.state)
            plan = b.plan(); b.clean(plan['approval_sha256'])
            self.assertNotIn('failed', b.state)

    def test_changed_source_during_build_fails_closed(self):
        self.config['command'] = [sys.executable, '-c', "from pathlib import Path; Path('source').write_text('raced')"]
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'inputs moved'): b.build()
            self.assertNotIn('candidate', b.state)

    def test_stale_cleanup_manifest_refused(self):
        with self.locked() as b:
            built = b.build(); b.reject(built['fingerprint']); plan = b.plan()
            Path(built['path']).write_text('changed')
            with self.assertRaises(m.Refused): b.clean(plan['approval_sha256'])
            self.assertTrue(Path(built['path']).exists())

    def test_interrupt_keeps_pending_ownership_for_manual_reconciliation(self):
        original = m.run
        def interrupt_builder(argv, **kwargs):
            if argv == self.config['command']:
                raise KeyboardInterrupt()
            return original(argv, **kwargs)
        with self.locked() as b:
            with patch.object(m, 'run', side_effect=interrupt_builder):
                with self.assertRaises(KeyboardInterrupt): b.build()
            self.assertIn('pending', b.state)
            self.assertNotIn('failed', b.state)
            with self.assertRaises(m.Refused): b.plan()

    def test_interrupted_pending_state_is_not_reclaimed(self):
        with self.locked() as b:
            b.state['pending'] = {'pid': 999999}; b.save()
            with self.assertRaises(m.Refused): b.build()
            with self.assertRaises(m.Refused): b.plan()

    def test_missing_lsof_is_fail_closed(self):
        with self.locked() as b:
            built = b.build()
            with patch.object(shutil, 'which', return_value=None):
                with self.assertRaisesRegex(m.Refused, 'lsof'): b.reject(built['fingerprint'])

    def fake_lsof(self, returncode, stdout='', stderr=''):
        real_run = subprocess.run
        calls = []
        def run(argv, *args, **kwargs):
            if argv and argv[0] == 'lsof':
                calls.append(list(argv))
                return subprocess.CompletedProcess(argv, returncode, stdout, stderr)
            return real_run(argv, *args, **kwargs)
        return patch.object(m.subprocess, 'run', side_effect=run), calls

    def test_unrelated_lsof_stat_warnings_do_not_block_retirement(self):
        # lsof can exit 1 (no match) while warning about unrelated mounts it cannot stat.
        warnings = ("lsof: WARNING: can't stat() tracefs file system /sys/kernel/debug/tracing\n"
                    "      Output information may be incomplete.\n"
                    "lsof: WARNING: can't stat() overlay file system /var/lib/docker/overlay2/abc/merged\n"
                    "      Output information may be incomplete.\n")
        fake, calls = self.fake_lsof(1, '', warnings)
        with self.locked() as b:
            built = b.build()
            with fake: result = b.reject(built['fingerprint'])
            self.assertEqual(result['result'], 'REJECTED_NOT_DELETED')
            self.assertIn('failed', b.state)
        self.assertEqual(calls, [['lsof', '-nP', '--', built['path']]])

    def test_lsof_inspection_failures_still_refuse(self):
        with self.locked() as b:
            built = b.build()
            path = built['path']
            cases = [
                (0, f'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\npython 1 u 3r REG 0,1 1 2 {path}\n', '', 'in use'),
                (1, f'python 1 u 3r REG 0,1 1 2 {path}\n', '', 'in use'),
                (1, '', f'lsof: status error on {path}: No such file or directory\n', 'inspection failed'),
                (1, '', 'lsof: WARNING: something else happened\n', 'inspection failed'),
                (1, '', f"lsof: WARNING: can't stat() overlay file system {Path(path).parent}\n"
                        "      Output information may be incomplete.\n", 'cannot inspect'),
                (1, '', "lsof: WARNING: can't stat() ext4 file system /\n", 'cannot inspect'),
                (1, '', f"lsof: WARNING: can't stat() fuse file system {path}/mnt\n", 'cannot inspect'),
                (2, '', '', 'exit 2'),
            ]
            for returncode, stdout, stderr, message in cases:
                with self.subTest(returncode=returncode, stdout=stdout, stderr=stderr):
                    fake, _ = self.fake_lsof(returncode, stdout, stderr)
                    with fake, self.assertRaisesRegex(m.Refused, message): b.reject(built['fingerprint'])
                    self.assertIn('candidate', b.state); self.assertNotIn('failed', b.state)

    def test_artifact_held_open_is_refused_by_real_lsof(self):
        with self.locked() as b:
            built = b.build()
            with open(built['path']):
                with self.assertRaisesRegex(m.Refused, 'in use'): b.reject(built['fingerprint'])
            self.assertIn('candidate', b.state)

    def test_symlink_replacement_before_cleanup_refused(self):
        with self.locked() as b:
            built = b.build(); b.reject(built['fingerprint']); plan = b.plan()
            p=Path(built['path']); p.unlink(); p.symlink_to(self.repo/'source')
            with self.assertRaises(m.Refused): b.clean(plan['approval_sha256'])
            self.assertEqual((self.repo/'source').read_text(), 'version one')

    def test_declared_scratch_is_retired_but_candidate_is_not(self):
        self.config['scratch'] = ['out/copy']
        self.config['command'] = [sys.executable, '-c',
            "exec(open('builder.py').read()); from pathlib import Path; Path('out/copy').write_text('scratch')"]
        with self.locked() as b:
            built = b.build()
            plan = b.plan()
            self.assertEqual([i['role'] for i in plan['items']], ['scratch'])
            b.clean(plan['approval_sha256'])
            self.assertTrue(Path(built['path']).exists())
            self.assertFalse((self.repo / 'out/copy').exists())
            self.assertEqual(b.build()['result'], 'REUSED')

    def test_unknown_scratch_and_overlaps_are_refused(self):
        self.config['scratch'] = ['out']
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'overlapping'): b.build()
        self.config['scratch'] = ['out/copy']
        (self.repo/'out').mkdir(); (self.repo/'out/copy').write_text('unowned')
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'unowned scratch'): b.build()

    def test_cli_is_exercised_and_accept_preserves_filename(self):
        # The CLI runs in a subprocess, so the patched guard does not apply there:
        # the real 20 GiB hard floor is enforced and cannot be bypassed by design.
        if shutil.disk_usage(self.base).free < 20 * 2**30:
            self.skipTest('host has less free disk than the bounded-build hard floor (20 GiB)')
        config_path=self.base/'config.json'; config_path.write_text(json.dumps(self.config))
        script=Path(__file__).resolve().parents[1]/'bounded_build.py'
        command=[sys.executable,str(script),'run','--repo',str(self.repo),'--config',str(config_path),'--store',str(self.base/'registry'),'--','--fixture-argument']
        first=json.loads(subprocess.check_output(command,text=True))
        second=json.loads(subprocess.check_output(command,text=True))
        self.assertEqual((first['result'],second['result']),('BUILT','REUSED'))
        with self.locked() as b:
            result=b.promote(first['fingerprint'])
            self.assertEqual(Path(result['path']).name,'artifact')
            self.assertTrue(Path(result['path']).is_file())

    def test_credentials_not_in_child_environment(self):
        with patch.dict(os.environ, {'GH_TOKEN':'test-token','GITHUB_TOKEN':'test-token','UNDECLARED_BUILD_FLAG':'bad'}):
            env = self.manager.environment()
            self.assertNotIn('GH_TOKEN', env); self.assertNotIn('GITHUB_TOKEN', env)
            self.assertNotIn('UNDECLARED_BUILD_FLAG', env)


class HeadroomTests(unittest.TestCase):
    def test_warning_floor_and_hard_floor(self):
        usage = shutil.disk_usage('.')
        for free, reserve, allowed in [(31,0,True),(29,0,True),(19,0,False),(23,4,False),(24,4,True)]:
            with self.subTest(free=free, reserve=reserve):
                with patch.object(shutil, 'disk_usage', return_value=type(usage)(100*2**30,0,free*2**30)):
                    if allowed: self.assertEqual(m.guard('.',reserve), free)
                    else:
                        with self.assertRaises(m.Refused): m.guard('.',reserve)


if __name__ == '__main__':
    unittest.main()
