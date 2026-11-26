#!/usr/bin/env python3
"""Stdlib-only, opt-in bounded local builds. No installation or scheduler.

Vendored identically in tic-tools repositories. See docs/BUILD-STORAGE.md.
"""
from __future__ import annotations
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
from typing import Any
import time


class Refused(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def default_registry(common, configuration):
    # HOME may be rewritten by agent profiles. Ownership locks must still converge.
    canonical_repo = Path(common).resolve(strict=True).parent
    return canonical_repo.parent / '.tic-tools-builds' / digest([common, configuration])[:20]


def run(argv, **kwargs):
    return subprocess.run(argv, check=True, **kwargs)


def file_hash(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(4 * 1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def no_links(path):
    for item in (path, *path.parents):
        require(not item.is_symlink(), f'symlink refused: {item}')


LSOF_STAT_WARNING = re.compile(r"^lsof: WARNING: can't stat\(\) \S+ file system (/.*)$")
LSOF_INCOMPLETE = 'Output information may be incomplete.'


def lsof_verdict(path, returncode, stdout, stderr):
    """Refuse unless lsof showed that nothing has `path` open.

    `lsof -- <path>` and `lsof +D <path>` list only matches for the artifact, so
    exit 0 or any stdout means in use. Exit 1 with empty stdout means no match,
    but only when every stderr line is a `can't stat()` warning (or its
    continuation line) for a file system unrelated to the artifact. Anything
    else, such as a status error on the artifact or a warning for a mount that
    contains or sits inside it, leaves the check incomplete and fails closed.
    """
    require(returncode in (0, 1), f'lsof inspection failed (exit {returncode})')
    require(returncode == 1 and not stdout.strip(), 'artifact open/in use')
    target = Path(path)
    for line in stderr.splitlines():
        if not line.strip() or line.strip() == LSOF_INCOMPLETE:
            continue
        match = LSOF_STAT_WARNING.match(line)
        if match is None:
            raise Refused(f'lsof inspection failed: {line.strip()[:200]}')
        mount = Path(match.group(1))
        related = mount == target or mount in target.parents or target in mount.parents
        require(not related, f'lsof inspection failed: cannot inspect file system at {mount}')


def inventory(path):
    """Hash modes, paths and bytes; reject links/special files, never follow them."""
    no_links(path)
    require(path.exists(), f'missing input/artifact: {path}')
    entries = [path] if path.is_file() else [path, *sorted(path.rglob('*'))]
    rows = []
    for p in entries:
        no_links(p)
        s = p.lstat()
        require(stat.S_ISREG(s.st_mode) or stat.S_ISDIR(s.st_mode), f'special file refused: {p}')
        require(not p.is_file() or s.st_nlink == 1, f'hard-linked file refused: {p}')
        rows.append([str(p.relative_to(path)) if p != path else '.', stat.S_IMODE(s.st_mode),
                     file_hash(p) if p.is_file() else 'directory'])
    return digest(rows)


def atomic_json(path, value):
    no_links(path)
    tmp = path.with_name(path.name + '.tmp')
    no_links(tmp)
    require(not tmp.exists(), f'unknown interrupted write: {tmp}')
    with tmp.open('x') as stream:
        json.dump(value, stream, indent=2, sort_keys=True)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(tmp, path)


def guard(path, reserve_gib=0):
    require(reserve_gib >= 0, 'reserve must be nonnegative')
    free = shutil.disk_usage(path).free / 2**30
    if free < 30:
        print(f'WARNING: only {free:.2f} GiB free (warning floor 30 GiB)', file=sys.stderr)
    require(free >= 20 + reserve_gib,
            f'bulk operation refused: {free:.2f} GiB free; need 20 GiB + {reserve_gib:g} GiB operation reserve')
    return free


class Manager:
    def __init__(self, repo, config, store):
        self.repo = Path(repo).absolute()
        no_links(self.repo)
        self.config = config
        self.store = Path(store).absolute()
        no_links(self.store)
        require(self.repo.is_dir(), 'repository missing')
        self.common = self.git('rev-parse', '--path-format=absolute', '--git-common-dir').strip()
        require(self.git('rev-parse', '--show-toplevel').strip() == str(self.repo), 'use repository root')
        require(self.store != self.repo and self.repo not in self.store.parents,
                'registry must be outside the source worktree')
        self.identity = {'schema': 1, 'repository': self.common, 'configuration': config['name']}
        self.state: dict[str, Any] = {}

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], text=True,
                                       env=dict(os.environ, GIT_OPTIONAL_LOCKS='0'))

    @contextlib.contextmanager
    def locked(self):
        no_links(self.store)
        if not self.store.exists():
            self.store.mkdir(parents=True)
        no_links(self.store / '.lock')
        with (self.store / '.lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Refused('another worker owns this build configuration')
            allowed = {'.lock', 'state.json', 'current', 'superseded', 'build.log'}
            require(not set(p.name for p in self.store.iterdir()) - allowed, 'unknown registry contents')
            path = self.store / 'state.json'
            no_links(path)
            if path.exists():
                self.state = json.loads(path.read_text())
                require(self.state.get('identity') == self.identity, 'foreign registry refused')
            else:
                require(set(p.name for p in self.store.iterdir()) == {'.lock'}, 'unowned store refused')
                self.state = {'identity': self.identity}
                self.save()
            try:
                yield self
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)

    def save(self):
        atomic_json(self.store / 'state.json', self.state)

    def generated_path(self, template):
        if 'version_plist' in self.config:
            metadata = plistlib.loads((self.repo / self.config['version_plist']).read_bytes())
            template = template.replace('{version}', str(metadata['CFBundleShortVersionString']))
            template = template.replace('{build}', str(metadata['CFBundleVersion']))
        rel = Path(template)
        require(not rel.is_absolute() and '..' not in rel.parts and rel.parts, 'unsafe output')
        require(rel.parts[0] not in ('.git', '.'), 'Git/source root output refused')
        path = self.repo / rel
        no_links(path)
        require(not self.git('ls-files', '--', str(rel)).strip(), 'tracked/source output refused')
        return path

    def output(self):
        return self.generated_path(self.config['output'])

    def scratch_paths(self):
        paths = [self.generated_path(p) for p in self.config.get('scratch', [])]
        all_paths = [self.output(), *paths]
        require(len(set(all_paths)) == len(all_paths), 'duplicate output/scratch paths')
        require(not any(a in b.parents for a in all_paths for b in all_paths if a != b),
                'overlapping output/scratch paths')
        return paths

    def record_scratch(self):
        self.state['scratch'] = [{'path': str(p), 'repo': str(self.repo), 'sha256': inventory(p)}
                                 for p in self.scratch_paths() if p.exists()]

    def environment(self):
        # Hermetic allowlist; do not inherit credentials, arbitrary compiler flags or tokens.
        env = {k: os.environ[k] for k in ('HOME', 'PATH', 'USER', 'LANG', 'TMPDIR', 'DEVELOPER_DIR') if k in os.environ}
        env['PYTHONDONTWRITEBYTECODE'] = '1'
        for name in self.config.get('environment', []):
            require(name not in ('GH_TOKEN', 'GITHUB_TOKEN'), 'token forwarding forbidden')
            if name in os.environ:
                env[name] = os.environ[name]
        for name, value in self.config.get('set_environment', {}).items():
            require(name not in ('GH_TOKEN', 'GITHUB_TOKEN'), 'token forwarding forbidden')
            env[name] = value.replace('{repo}', str(self.repo))
        return env

    def source_identity(self, extra_args):
        names = self.git('ls-files', '-z', '--cached', '--others', '--exclude-standard').split('\0')
        rows = []
        output = self.output()
        for name in sorted(set(n for n in names if n)):
            p = self.repo / name
            require(p != output and output not in p.parents, 'output is not ignored; add it to .gitignore')
            no_links(p)
            rows.append([name, inventory(p) if p.exists() else 'deleted'])
        env = self.environment()
        external = []
        for template in self.config.get('inputs', []):
            value = template
            for key, val in env.items():
                value = value.replace('{env:' + key + '}', val)
            require('{env:' not in value, f'missing explicit build input: {template}')
            p = Path(value.replace('{repo}', str(self.repo))).expanduser().absolute()
            # Explicit dependency roots may themselves be owner-provisioned symlinks.
            resolved = p.resolve(strict=True)
            external.append([str(p), str(resolved), inventory(resolved)])
        tools = []
        for argv in self.config['toolchain']:
            result = run(argv, cwd=self.repo, env=env, capture_output=True, text=True)
            tools.append([argv, result.stdout, result.stderr])
        return digest({'head': self.git('rev-parse', 'HEAD').strip(), 'source': rows,
                       'dependencies': external, 'config': self.config, 'arguments': extra_args,
                       'platform': [platform.system(), platform.release(), platform.machine()],
                       'environment_hash': digest(env), 'toolchain': tools})

    def verify(self, item):
        path = Path(item['path'])
        require(inventory(path) == item['sha256'], 'artifact changed since verification')
        for argv in self.config['verify']:
            run([a.replace('{artifact}', str(path)) for a in argv], cwd=self.repo,
                env=self.environment(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def build(self, extra_args=()):
        require('pending' not in self.state, 'interrupted build requires manual reconciliation; no automatic stale-lock cleanup')
        require('superseded' not in self.state and 'failed' not in self.state,
                'close out superseded/failed output before another build')
        before = self.source_identity(list(extra_args))
        for role in ('candidate', 'current'):
            item = self.state.get(role)
            if item and item['fingerprint'] == before:
                self.verify(item)
                return {'result': 'REUSED', 'role': role, 'path': item['path'], 'fingerprint': before}
        require('candidate' not in self.state, 'candidate is protected; accept or explicitly reject it before rebuilding')
        require(not self.state.get('scratch'), 'close out completed scratch before a changed-input build')
        for p in self.scratch_paths():
            require(not p.exists(), f'unowned scratch exists: {p}')
        output = self.output()
        require(not output.exists(), 'unowned output exists; reconcile it, never overwrite it')
        require(not any((self.store / n).exists() for n in ('superseded',)), 'unreconciled storage slot')
        free = guard(self.repo, self.config.get('reserve_gib', 4))
        self.state['pending'] = {'path': str(output), 'repo': str(self.repo), 'fingerprint': before, 'pid': os.getpid()}
        self.save()
        log = self.store / 'build.log'
        no_links(log)
        try:
            with log.open('w') as stream:
                run(self.config['command'] + list(extra_args), cwd=self.repo, env=self.environment(),
                    stdout=stream, stderr=subprocess.STDOUT)
            require(before == self.source_identity(list(extra_args)), 'inputs moved while building')
            item = {'path': str(output), 'repo': str(self.repo), 'fingerprint': before, 'sha256': inventory(output)}
            self.verify(item)
        except Exception:
            # Interrupts leave durable pending ownership; never guess orphan children are idle.
            # Only the predeclared, previously absent output can become failed output.
            self.state['failed'] = dict(self.state.pop('pending'))
            self.state['failed']['sha256'] = inventory(output) if output.exists() else None
            self.record_scratch()
            self.save()
            raise
        self.state.pop('pending')
        self.state['candidate'] = item
        self.record_scratch()
        self.save()
        return {'result': 'BUILT', 'path': str(output), 'fingerprint': before, 'free_gib_before': free}

    def idle(self, item):
        path = Path(item['path'])
        no_links(path)
        if not path.exists():
            require(item.get('sha256') is None, 'registered artifact disappeared')
            return
        require(inventory(path) == item['sha256'], 'changed artifact is not eligible for cleanup')
        # Fail closed without lsof. A current working directory also counts as open.
        require(shutil.which('lsof') is not None, 'lsof is required for retirement checks')
        argv = ['lsof', '-nP', '+D', str(path)] if path.is_dir() else ['lsof', '-nP', '--', str(path)]
        result = subprocess.run(argv, capture_output=True, text=True)
        lsof_verdict(path, result.returncode, result.stdout, result.stderr)
        commands = subprocess.check_output(['ps', '-axo', 'command'], text=True)
        require(str(path) not in commands, 'active process references artifact')

    def promote(self, fingerprint):
        require('candidate' in self.state, 'no candidate')
        require(not any(k in self.state for k in ('superseded', 'failed', 'pending')), 'closeout required first')
        item = self.state['candidate']
        require(item['fingerprint'] == fingerprint, 'promotion requires exact candidate fingerprint')
        self.verify(item)
        self.idle(item)
        current = self.state.get('current')
        if current:
            self.idle(current)
        dest = self.store / 'current'
        prior = self.store / 'superseded'
        no_links(dest); no_links(prior)
        require(not prior.exists(), 'unknown superseded slot')
        if current:
            require(Path(current['path']).parent == dest, 'current slot mismatch')
            require(list(dest.iterdir()) == [Path(current['path'])], 'unknown current slot contents')
            dest.rename(prior)
        else:
            require(not dest.exists(), 'unknown current slot')
        dest.mkdir()
        target = dest / Path(item['path']).name
        try:
            Path(item['path']).rename(target)
        except BaseException:
            dest.rmdir()
            if current:
                prior.rename(dest)
            raise
        if current:
            self.state['superseded'] = dict(current, path=str(prior / Path(current['path']).name))
        self.state['current'] = dict(self.state.pop('candidate'), path=str(target))
        self.save()
        return {'result': 'ACCEPTED_LOCAL_ARTIFACT_ONLY', 'path': str(target), 'installed': False}

    def reject(self, fingerprint):
        require('candidate' in self.state and 'failed' not in self.state, 'no candidate or failed slot occupied')
        item = self.state['candidate']
        require(item['fingerprint'] == fingerprint, 'rejection requires exact fingerprint')
        self.verify(item)
        self.idle(item)
        self.state['failed'] = self.state.pop('candidate')
        self.save()
        return {'result': 'REJECTED_NOT_DELETED', 'path': item['path']}

    def plan(self) -> dict:
        require('pending' not in self.state, 'active/interrupted ownership unresolved')
        items = []
        for role in ('superseded', 'failed'):
            if role not in self.state:
                continue
            item = self.state[role]
            path = Path(item['path'])
            if role == 'superseded':
                require(path.parent == self.store / 'superseded' and list(path.parent.iterdir()) == [path], 'unknown superseded path')
            else:
                require(item['repo'] == str(self.repo) and path == self.output(), 'foreign failed output')
            require(not any(path == Path(self.state[k]['path']) for k in ('current', 'candidate') if k in self.state),
                    'current/candidate protected')
            self.idle(item)
            # Source that appeared after the build is never a deletion target.
            if self.repo in path.parents:
                require(not self.git('ls-files', '--', str(path.relative_to(self.repo))).strip(), 'source protected')
            items.append({'role': role, 'path': str(path), 'sha256': item['sha256']})
        for item in self.state.get('scratch', []):
            path = Path(item['path'])
            require(item['repo'] == str(self.repo) and path in self.scratch_paths(), 'foreign/unknown scratch')
            self.idle(item)
            items.append({'role': 'scratch', 'path': str(path), 'sha256': item['sha256']})
        body = {'identity': self.identity, 'state_sha256': digest(self.state), 'items': items}
        return dict(body, approval_sha256=digest(body))

    def clean(self, approval):
        plan = self.plan()
        require(plan['approval_sha256'] == approval, 'cleanup approval is stale or wrong')
        # One locked exact-set operation, no globs, no general rm interface.
        for item in plan['items']:
            path = Path(item['path'])
            no_links(path)
            if path.is_dir():
                shutil.rmtree(path)
            elif path.exists():
                path.unlink()
            require(not path.exists(), 'cleanup incomplete')
            if item['role'] == 'scratch':
                self.state['scratch'] = [s for s in self.state['scratch'] if s['path'] != str(path)]
            else:
                self.state.pop(item['role'])
                if item['role'] == 'superseded':
                    path.parent.rmdir()  # now-empty registered slot, never a recursive parent removal
        self.save()
        return {'result': 'CLEANED', 'items': plan['items'], 'free_gib': shutil.disk_usage(self.repo).free / 2**30}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['run', 'identity', 'status', 'plan', 'clean', 'accept', 'reject', 'guard'])
    parser.add_argument('--repo', type=Path, default=Path.cwd())
    parser.add_argument('--config', type=Path, default=Path('scripts/bounded-build.json'))
    parser.add_argument('--store', type=Path)
    parser.add_argument('--approval', default='')
    parser.add_argument('--fingerprint', default='')
    parser.add_argument('build_args', nargs='*')
    # Separate raw builder arguments explicitly, avoiding argparse's option/nargs ambiguity.
    arguments = sys.argv[1:]
    builder_args = []
    if '--' in arguments:
        split = arguments.index('--')
        builder_args, arguments = arguments[split + 1:], arguments[:split]
    args = parser.parse_args(arguments)
    args.build_args += builder_args
    if args.action == 'guard':
        print(json.dumps({'free_gib': guard(args.repo)})); return
    config_path = args.config if args.config.is_absolute() else args.repo / args.config
    no_links(config_path)
    config = json.loads(config_path.read_text())
    require(config.get('command') and config.get('verify') and config.get('toolchain'), 'build, verify and toolchain commands required')
    common = subprocess.check_output(['git', '-C', str(args.repo), 'rev-parse', '--path-format=absolute', '--git-common-dir'], text=True).strip()
    store = args.store or default_registry(common, config['name'])
    manager = Manager(args.repo, config, store)
    with manager.locked():
        if args.action == 'run': value = manager.build(args.build_args)
        elif args.action == 'identity': value = {'fingerprint': manager.source_identity(args.build_args)}
        elif args.action == 'status': value = manager.state
        elif args.action == 'plan': value = manager.plan()
        elif args.action == 'clean': value = manager.clean(args.approval)
        elif args.action == 'accept': value = manager.promote(args.fingerprint)
        else: value = manager.reject(args.fingerprint)
    print(json.dumps(value, indent=2))


if __name__ == '__main__':
    try:
        main()
    except (Refused, OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'REFUSED: {exc}', file=sys.stderr)
        sys.exit(1)
