#!/usr/bin/env python3
"""Remove build-machine paths from the bundled relocatable Python runtime."""

from __future__ import annotations

from pathlib import Path
import shutil
import sys
from typing import NoReturn

PLACEHOLDER = "__VOICEHUB_PYTHON_PREFIX__"
KEEP_BINARIES = {"python", "python3", "python3.13"}


def fail(message: str) -> NoReturn:
    raise SystemExit(f"python runtime relocation error: {message}")


def main() -> int:
    if len(sys.argv) != 3:
        raise SystemExit(
            f"usage: {Path(sys.argv[0]).name} PYTHON_ROOT ORIGINAL_PREFIX"
        )
    root = Path(sys.argv[1]).resolve(strict=True)
    source_prefix = sys.argv[2]
    if not root.is_dir() or not source_prefix.startswith("/"):
        fail("runtime root and original prefix must be absolute")

    binary_dir = root / "bin"
    for entry in binary_dir.iterdir():
        if entry.name not in KEEP_BINARIES:
            if entry.is_dir() and not entry.is_symlink():
                shutil.rmtree(entry)
            else:
                entry.unlink()

    for bytecode in root.rglob("*.pyc"):
        bytecode.unlink()
    for cache in sorted(root.rglob("__pycache__"), reverse=True):
        if cache.is_dir() and not cache.is_symlink():
            shutil.rmtree(cache)

    sysconfig_files = sorted((root / "lib").glob("python*/_sysconfigdata_*.py"))
    if not sysconfig_files:
        fail("sysconfig data file is missing")
    replacement_count = 0
    suffix = """

# Voice Hub relocates the standalone runtime inside the app bundle. Resolve
# installation paths from this file rather than retaining the build machine.
from pathlib import Path as _VoiceHubPath
_voicehub_python_prefix = str(_VoiceHubPath(__file__).resolve().parents[2])
for _voicehub_key, _voicehub_value in list(build_time_vars.items()):
    if isinstance(_voicehub_value, str):
        build_time_vars[_voicehub_key] = _voicehub_value.replace(
            \"__VOICEHUB_PYTHON_PREFIX__\", _voicehub_python_prefix
        )
"""
    for path in sysconfig_files:
        text = path.read_text(encoding="utf-8")
        found = text.count(source_prefix)
        replacement_count += found
        text = text.replace(source_prefix, PLACEHOLDER)
        if "_voicehub_python_prefix" not in text:
            text += suffix
        path.write_text(text, encoding="utf-8")
    if replacement_count == 0:
        fail("original prefix was not present in sysconfig data")

    for path in root.rglob("*"):
        if path.is_file() and not path.is_symlink():
            try:
                data = path.read_bytes()
            except OSError as error:
                fail(f"cannot inspect {path.relative_to(root)}: {error}")
            if source_prefix.encode() in data:
                fail(f"original prefix remains in {path.relative_to(root)}")

    print(
        f"python_runtime_relocation=passed sysconfig_replacements={replacement_count}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
