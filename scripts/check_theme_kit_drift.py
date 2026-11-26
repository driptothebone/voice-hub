#!/usr/bin/env python3
"""Compare an app's vendored copy of the tic-tools theme kit with this kit.

Usage:
  scripts/check_theme_kit_drift.py <app-repo> [--vendored <path>] [--kit <path>] [--json]
  scripts/check_theme_kit_drift.py --verify-lock    # kit maintainers: version bumped?
  scripts/check_theme_kit_drift.py --write-lock     # after bumping the version

<app-repo> is the app's checkout. --vendored is the app's copy of the kit
folder (relative to <app-repo> or absolute); without it the script looks for
the one folder in <app-repo> that holds `TicToolsTheme.swift` with a
`TicToolsThemeKit` version line. --kit defaults to this repo's
`VoiceHub/Sources/TicToolsTheme`.

The kit hash is SHA-256 over every file's relative path and SHA-256, sorted
(`.DS_Store` ignored), so it changes with any byte, rename, addition or
removal. Comparison and lock verification are read-only; only --write-lock writes.

`scripts/theme-kit.lock` records the kit's version and hash. `--verify-lock`
fails (exit 1) when the kit's files changed but the lock still names the same
version, i.e. someone edited the kit without bumping `TicToolsThemeKit.version`
(apps could then hold two different copies that both claim one version).
`--write-lock` rewrites the lock; it refuses if the version was not bumped
since the content last changed.

Exit codes: 0 = the copy matches, 1 = drift, 2 = usage error or no copy found.
"""

import argparse
import hashlib
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_KIT = os.path.join(ROOT, "VoiceHub", "Sources", "TicToolsTheme")
MARKER = "TicToolsTheme.swift"
VERSION_RE = re.compile(r'public static let version = "([^"]+)"')
IGNORED_NAMES = {".DS_Store"}
SKIPPED_DIRS = {".git", ".build", "node_modules", "DerivedData", ".swiftpm", "dist"}
LOCK = os.path.join(ROOT, "scripts", "theme-kit.lock")


def read_lock():
    try:
        with open(LOCK, encoding="utf-8") as handle:
            fields = dict(line.split("=", 1) for line in handle.read().split() if "=" in line)
        return fields.get("version"), fields.get("hash")
    except OSError:
        return None, None


def lock_command(write):
    version, digest = kit_version(DEFAULT_KIT), kit_hash(file_hashes(DEFAULT_KIT))
    locked_version, locked_hash = read_lock()
    if write:
        if locked_version == version and locked_hash != digest:
            print(f"error: the kit changed but its version is still {version}; bump TicToolsThemeKit.version first",
                  file=sys.stderr)
            return 1
        with open(LOCK, "w", encoding="utf-8") as handle:
            handle.write(f"version={version}\nhash={digest}\n")
        print(f"wrote lock: {version} {digest[:16]}")
        return 0
    if locked_hash == digest and locked_version == version:
        print(f"LOCK OK  {version} {digest[:16]}")
        return 0
    if locked_version == version:
        print(f"LOCK STALE: the kit changed but its version is still {version} (bump it, then --write-lock)")
    else:
        print(f"LOCK STALE: kit {version} {digest[:16]} vs lock {locked_version} {(locked_hash or '?')[:16]} (run --write-lock)")
    return 1


def file_hashes(folder):
    """{relative path: sha256} for every file under folder."""
    hashes = {}
    for directory, subdirs, files in os.walk(folder):
        subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS)
        for name in files:
            if name in IGNORED_NAMES:
                continue
            path = os.path.join(directory, name)
            rel = os.path.relpath(path, folder).replace(os.sep, "/")
            with open(path, "rb") as handle:
                hashes[rel] = hashlib.sha256(handle.read()).hexdigest()
    return hashes


def kit_hash(hashes):
    digest = hashlib.sha256()
    for rel in sorted(hashes):
        digest.update(f"{rel}\0{hashes[rel]}\n".encode())
    return digest.hexdigest()


def kit_version(folder):
    try:
        with open(os.path.join(folder, MARKER), encoding="utf-8") as handle:
            match = VERSION_RE.search(handle.read())
    except OSError:
        return None
    return match.group(1) if match else None


def find_vendored(app_repo):
    found = []
    for directory, subdirs, files in os.walk(app_repo):
        subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS)
        if MARKER in files and kit_version(directory):
            found.append(directory)
    return found


def main(argv):
    if argv in (["--verify-lock"], ["--write-lock"]):
        return lock_command(write=argv[0] == "--write-lock")
    parser = argparse.ArgumentParser(description="Report drift between an app's vendored theme kit and this kit.")
    parser.add_argument("app_repo")
    parser.add_argument("--vendored", help="the app's copy of the kit folder")
    parser.add_argument("--kit", default=DEFAULT_KIT, help="the reference kit folder (default: this repo's)")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    args = parser.parse_args(argv)

    app_repo = os.path.abspath(args.app_repo)
    kit = os.path.abspath(args.kit)
    if not os.path.isdir(app_repo):
        print(f"error: app repo not found: {app_repo}", file=sys.stderr)
        return 2
    if not kit_version(kit):
        print(f"error: no kit (with a version line) at {kit}", file=sys.stderr)
        return 2

    if args.vendored:
        vendored = args.vendored if os.path.isabs(args.vendored) else os.path.join(app_repo, args.vendored)
        vendored = os.path.abspath(vendored)
        if not os.path.isdir(vendored):
            print(f"error: vendored copy not found: {vendored}", file=sys.stderr)
            return 2
    else:
        candidates = [c for c in find_vendored(app_repo) if os.path.abspath(c) != kit]
        if len(candidates) != 1:
            what = "no vendored copy" if not candidates else f"{len(candidates)} candidate copies"
            print(f"error: {what} of the kit in {app_repo}; pass --vendored", file=sys.stderr)
            for candidate in candidates:
                print(f"  {candidate}", file=sys.stderr)
            return 2
        vendored = os.path.abspath(candidates[0])

    reference, copy = file_hashes(kit), file_hashes(vendored)
    report = {
        "kit": {"path": kit, "version": kit_version(kit), "hash": kit_hash(reference)},
        "vendored": {"path": vendored, "version": kit_version(vendored), "hash": kit_hash(copy)},
        "missing": sorted(set(reference) - set(copy)),
        "extra": sorted(set(copy) - set(reference)),
        "changed": sorted(rel for rel in set(reference) & set(copy) if reference[rel] != copy[rel]),
    }
    match = report["kit"]["hash"] == report["vendored"]["hash"]
    if match:
        status = "MATCH"
    elif report["kit"]["version"] == report["vendored"]["version"]:
        status = "DRIFT (same version, different files: edited in place?)"
    else:
        status = f"DRIFT (version {report['vendored']['version']} vs kit {report['kit']['version']})"
    report["status"] = status

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"{status}")
        for side in ("kit", "vendored"):
            info = report[side]
            print(f"  {side:<9} {info['version'] or '?':<8} {info['hash'][:16]}  {info['path']}")
        for key in ("missing", "extra", "changed"):
            for rel in report[key]:
                print(f"  {key:<8} {rel}")
    return 0 if match else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
