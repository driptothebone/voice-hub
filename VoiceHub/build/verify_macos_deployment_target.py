#!/usr/bin/env python3
"""Fail closed when any packaged Mach-O slice targets non-macOS or newer macOS."""
from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

MACHO_MAGIC = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}


def version(value: str) -> tuple[int, int, int]:
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", value):
        raise ValueError(f"invalid macOS version: {value}")
    parts = list(map(int, value.split("."))) + [0, 0]
    return parts[0], parts[1], parts[2]


def is_macho(path: Path) -> bool:
    if not path.is_file():
        if path.is_symlink() and not path.exists():
            raise RuntimeError(f"broken symlink: {path}")
        return False
    with path.open("rb") as stream:
        return stream.read(4) in MACHO_MAGIC


def run(*args: str) -> str:
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def slices(path: Path) -> list[str]:
    result = run("lipo", "-archs", str(path)).split()
    if not result:
        raise RuntimeError("lipo reported no architectures")
    return result


def parse_target(output: str) -> str:
    if "cmd LC_BUILD_VERSION" in output:
        platforms = re.findall(r"(?m)^\s*platform\s+(\S+)\s*$", output)
        targets = re.findall(r"(?m)^\s*minos\s+(\S+)\s*$", output)
        if platforms != ["MACOS"]:
            raise RuntimeError(f"expected one macOS platform, got {platforms!r}")
    elif "cmd LC_VERSION_MIN_MACOSX" in output:
        targets = re.findall(r"(?m)^\s*version\s+(\S+)\s*$", output)
    else:
        raise RuntimeError("no macOS deployment load command")
    if len(targets) != 1:
        raise RuntimeError(f"expected one deployment target, got {targets!r}")
    version(targets[0])
    return targets[0]


def target_for_slice(path: Path, arch: str, architectures: list[str]) -> str:
    if len(architectures) == 1:
        return parse_target(run("xcrun", "vtool", "-show-build", str(path)))
    with tempfile.TemporaryDirectory(prefix="voicehub-macho-") as directory:
        thin = Path(directory) / "slice"
        # A failed universal extraction must not fall back to another slice.
        run("lipo", str(path), "-thin", arch, "-output", str(thin))
        return parse_target(run("xcrun", "vtool", "-show-build", str(thin)))


def audit(root: Path, maximum: str) -> tuple[int, list[str]]:
    ceiling = version(maximum)
    failures = []
    checked = 0
    for path in sorted(root.rglob("*")):
        try:
            if not is_macho(path):
                continue
            architectures = slices(path)
            for arch in architectures:
                checked += 1
                minimum = target_for_slice(path, arch, architectures)
                if version(minimum) > ceiling:
                    failures.append(f"{path}: {arch} minos {minimum} exceeds {maximum}")
                else:
                    print(f"OK {path}: {arch} minos {minimum}")
        except (OSError, subprocess.CalledProcessError, RuntimeError, ValueError) as error:
            failures.append(f"{path}: cannot verify deployment target: {error}")
    if not checked:
        failures.append(f"{root}: no Mach-O files found")
    return checked, failures


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--maximum", default="14.0")
    args = parser.parse_args()
    for command in ("lipo", "xcrun"):
        if shutil.which(command) is None:
            parser.error(f"required command not found: {command}")
    if not args.root.is_dir():
        parser.error(f"not a directory: {args.root}")
    checked, failures = audit(args.root, args.maximum)
    if failures:
        print("FAIL: macOS deployment-target audit\n" + "\n".join(failures), file=sys.stderr)
        return 1
    print(f"PASS: {checked} Mach-O slice(s) require macOS {args.maximum} or earlier")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
