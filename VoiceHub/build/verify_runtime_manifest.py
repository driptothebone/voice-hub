#!/usr/bin/env python3
"""Write or verify a complete SHA-256 manifest for a packaged runtime tree."""

from __future__ import annotations

import hashlib
import hmac
import os
import re
import shutil
import sys
from pathlib import Path, PurePosixPath
from typing import NoReturn

MANIFEST_NAME = "SHA256SUMS"
LINE_PATTERN = re.compile(r"^([0-9a-f]{64})  (.+)$")


def fail(message: str) -> "NoReturn":
    raise SystemExit(f"runtime manifest error: {message}")


def runtime_files(root: Path) -> dict[str, Path]:
    files: dict[str, Path] = {}
    for path in sorted(
        root.rglob("*"), key=lambda item: item.relative_to(root).as_posix()
    ):
        relative = path.relative_to(root).as_posix()
        if relative == MANIFEST_NAME:
            continue
        if path.is_symlink():
            fail(f"symlink is not allowed: {relative}")
        if path.is_dir():
            continue
        if not path.is_file():
            fail(f"non-regular entry is not allowed: {relative}")
        files[relative] = path
    return files


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def materialize_internal_symlinks(root: Path) -> None:
    for path in sorted(root.rglob("*")):
        if not path.is_symlink():
            continue
        relative = path.relative_to(root).as_posix()
        try:
            target = path.resolve(strict=True)
            target.relative_to(root)
        except (OSError, ValueError):
            fail(f"symlink escapes runtime root: {relative}")
        if not target.is_file():
            fail(f"symlink target is not a regular file: {relative}")
        temporary = path.with_name(f".{path.name}.materialized")
        temporary.unlink(missing_ok=True)
        shutil.copy2(target, temporary)
        os.replace(temporary, path)


def write_manifest(root: Path) -> None:
    temporary = root / f".{MANIFEST_NAME}.tmp"
    temporary.unlink(missing_ok=True)
    files = runtime_files(root)
    if not files:
        fail("runtime tree is empty")
    content = "".join(f"{digest(path)}  {relative}\n" for relative, path in files.items())
    temporary.write_text(content, encoding="utf-8")
    os.replace(temporary, root / MANIFEST_NAME)


def read_manifest(root: Path) -> dict[str, str]:
    manifest = root / MANIFEST_NAME
    if manifest.is_symlink() or not manifest.is_file():
        fail(f"{MANIFEST_NAME} must be a regular file")
    try:
        lines = manifest.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as error:
        fail(f"cannot read {MANIFEST_NAME}: {error}")
    expected: dict[str, str] = {}
    for line_number, line in enumerate(lines, start=1):
        match = LINE_PATTERN.fullmatch(line)
        if match is None:
            fail(f"malformed {MANIFEST_NAME} line {line_number}")
        checksum, relative = match.groups()
        pure = PurePosixPath(relative)
        if pure.is_absolute() or not pure.parts or ".." in pure.parts or "." in pure.parts:
            fail(f"unsafe manifest path: {relative}")
        if relative == MANIFEST_NAME or relative in expected:
            fail(f"duplicate or reserved manifest path: {relative}")
        expected[relative] = checksum
    if list(expected) != sorted(expected):
        fail(f"{MANIFEST_NAME} entries are not sorted")
    return expected


def verify_manifest(root: Path) -> None:
    expected = read_manifest(root)
    actual = runtime_files(root)
    if set(expected) != set(actual):
        missing = sorted(set(expected) - set(actual))
        unexpected = sorted(set(actual) - set(expected))
        fail(f"file set mismatch; missing={missing}, unexpected={unexpected}")
    for relative, path in actual.items():
        found = digest(path)
        if not hmac.compare_digest(found, expected[relative]):
            fail(f"checksum mismatch: {relative}")


def main() -> None:
    if len(sys.argv) != 3 or sys.argv[1] not in {"materialize", "write", "verify"}:
        raise SystemExit(
            f"usage: {Path(sys.argv[0]).name} materialize|write|verify RUNTIME_ROOT"
        )
    root = Path(sys.argv[2]).resolve(strict=True)
    if not root.is_dir():
        fail(f"not a directory: {root}")
    if sys.argv[1] == "materialize":
        materialize_internal_symlinks(root)
    elif sys.argv[1] == "write":
        write_manifest(root)
    else:
        verify_manifest(root)
    print(f"runtime_manifest_{sys.argv[1]}=passed files={len(runtime_files(root))}")


if __name__ == "__main__":
    main()
