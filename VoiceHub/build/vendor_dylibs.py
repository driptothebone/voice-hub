#!/usr/bin/env python3
"""Vendor Mach-O binaries and all non-system dylibs into an app bundle.

Every external tool failure, unresolved dependency, basename collision, rewrite,
and post-rewrite signature/dependency check is fatal.

Usage: vendor_dylibs.py <dest_bin_dir> <dest_lib_dir> <binary> [<binary> ...]
       vendor_dylibs.py --verify-only <binary-or-dylib> [<binary-or-dylib> ...]
"""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys

SYSTEM_PREFIXES = ("/usr/lib/", "/System/")


def _run_text(arguments: list[str]) -> str:
    return subprocess.run(
        arguments,
        check=True,
        capture_output=True,
        text=True,
    ).stdout


def _otool_records(arguments: list[str]) -> list[str]:
    """otool output without its header lines. A universal binary prints one
    "<path> (architecture <arch>):" header per slice, a thin one "<path>:"."""
    return [line.strip() for line in _run_text(arguments).splitlines()
            if line.strip() and not line.rstrip().endswith(":")]


def _otool_L(path: str) -> list[str]:
    return [line.split(" (")[0].strip() for line in _otool_records(["otool", "-L", path])]


def _install_ids(path: str) -> set[str]:
    """Every slice's LC_ID_DYLIB. Slices of one universal binary may differ
    (protobuf's _message.abi3.so carries a different bazel-out id per arch)."""
    return set(_otool_records(["otool", "-D", path]))


def _rpaths(path: str) -> list[str]:
    lines = _run_text(["otool", "-l", path]).splitlines()
    result: list[str] = []
    for index, line in enumerate(lines):
        if "cmd LC_RPATH" not in line:
            continue
        for candidate in lines[index:index + 4]:
            if "path " in candidate:
                result.append(candidate.split("path ", 1)[1].split(" (")[0].strip())
                break
    return result


def _resolve(dependency: str, owner: str) -> str | None:
    """Resolve a dependency reference to an absolute path when possible."""
    owner_directory = os.path.dirname(os.path.abspath(owner))
    if dependency.startswith(("@loader_path", "@executable_path")):
        path = dependency.replace("@loader_path", owner_directory)
        path = path.replace("@executable_path", owner_directory)
        return os.path.realpath(path)
    if dependency.startswith("@rpath/"):
        remainder = dependency[len("@rpath/"):]
        for rpath in _rpaths(owner):
            base = rpath.replace("@loader_path", owner_directory)
            base = base.replace("@executable_path", owner_directory)
            candidate = os.path.realpath(os.path.join(base, remainder))
            if os.path.exists(candidate):
                return candidate
        return None
    if os.path.isabs(dependency):
        return os.path.realpath(dependency)
    return None


def _nonsystem_deps(path: str):
    """Yield (original reference, resolved path), failing on unresolved entries."""
    owner = os.path.realpath(path)
    install_ids = _install_ids(path)
    for dependency in _otool_L(path):
        if dependency.startswith(SYSTEM_PREFIXES):
            continue
        if dependency in install_ids:
            continue
        resolved = _resolve(dependency, path)
        if resolved == owner:
            continue  # dylib LC_ID
        if resolved is None or not os.path.exists(resolved):
            raise RuntimeError(
                f"unresolved non-system dependency {dependency!r} required by {path}"
            )
        if resolved.startswith(SYSTEM_PREFIXES):
            continue
        yield dependency, resolved


def collect(owner: str, libdir: str, copied: dict[str, str]) -> dict[str, str]:
    """Recursively copy dependencies while rejecting basename collisions."""
    for reference, source in _nonsystem_deps(owner):
        name = os.path.basename(reference) if not reference.startswith("/") else os.path.basename(source)
        source = os.path.realpath(source)
        previous = copied.get(name)
        if previous is not None:
            if os.path.realpath(previous) != source:
                raise RuntimeError(
                    f"dylib basename collision for {name}: {previous} and {source}"
                )
            continue
        copied[name] = source
        destination = os.path.join(libdir, name)
        shutil.copy2(source, destination)
        os.chmod(destination, 0o755)
        collect(source, libdir, copied)
    return copied


def rewrite(path: str, is_lib: bool) -> None:
    relative_root = "@loader_path" if is_lib else "@loader_path/../lib"
    if is_lib:
        subprocess.run(
            ["install_name_tool", "-id", f"@loader_path/{os.path.basename(path)}", path],
            check=True,
            capture_output=True,
        )
    for reference, source in _nonsystem_deps(path):
        name = os.path.basename(reference) if not reference.startswith("/") else os.path.basename(source)
        subprocess.run(
            ["install_name_tool", "-change", reference, f"{relative_root}/{name}", path],
            check=True,
            capture_output=True,
        )
    # All dependencies now use loader-relative names; build search paths are unused.
    for rpath in _rpaths(path):
        subprocess.run(["install_name_tool", "-delete_rpath", rpath, path],
                       check=True, capture_output=True)
    if _rpaths(path):
        raise RuntimeError(f"stale rpath after rewrite: {path}")
    # install_name_tool invalidates the signature; arm64 SIGKILLs broken signatures.
    subprocess.run(
        ["codesign", "--force", "--sign", "-", path],
        check=True,
        capture_output=True,
    )


def verify_rewritten(path: str) -> None:
    owner = os.path.realpath(path)
    if _rpaths(path):
        raise RuntimeError(f"unexpected rpath in rewritten binary: {path}")
    for dependency in _otool_L(path):
        if dependency.startswith(SYSTEM_PREFIXES):
            continue
        resolved = _resolve(dependency, path)
        if resolved == owner:
            continue
        if not dependency.startswith("@loader_path/"):
            raise RuntimeError(
                f"non-system dependency was not rewritten in {path}: {dependency}"
            )
        if resolved is None or not os.path.exists(resolved):
            raise RuntimeError(
                f"rewritten dependency does not resolve in bundle for {path}: {dependency}"
            )
    subprocess.run(
        ["codesign", "--verify", "--strict", path],
        check=True,
        capture_output=True,
    )


def sanitize_tree(root: str) -> None:
    """Remove build-only paths from embedded wheels too, then verify with otool."""
    root_path = Path(root).resolve()
    binaries = []
    for path in root_path.rglob("*"):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open("rb") as stream:
            magic = stream.read(4)
        if magic not in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
            continue
        binaries.append(str(path))
        for rpath in _rpaths(str(path)):
            if not rpath.startswith(("@loader_path", "@executable_path")):
                subprocess.run(["install_name_tool", "-delete_rpath", rpath, str(path)], check=True)
        if any(identity.startswith("/") for identity in _install_ids(str(path))):
            subprocess.run(["install_name_tool", "-id", "@loader_path/" + path.name, str(path)], check=True)
    for path in binaries:
        if any(not r.startswith(("@loader_path", "@executable_path")) for r in _rpaths(path)):
            raise RuntimeError(f"stale build rpath in {path}")
        for reference, resolved in _nonsystem_deps(path):
            if root_path not in Path(resolved).parents:
                raise RuntimeError(f"dependency escapes runtime: {reference}")
        subprocess.run(["codesign", "--force", "--sign", "-", path], check=True, capture_output=True)
        subprocess.run(["codesign", "--verify", "--strict", path], check=True, capture_output=True)
    print(f"sanitized and verified {len(binaries)} Mach-O files")


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--sanitize-tree":
        sanitize_tree(sys.argv[2])
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "--verify-only":
        for path in sys.argv[2:]:
            verify_rewritten(path)
        print(f"  verified {len(sys.argv) - 2} staged Mach-O file(s)")
        return
    if len(sys.argv) < 4:
        raise SystemExit(
            "usage: vendor_dylibs.py <dest_bin_dir> <dest_lib_dir> <binary> [<binary> ...]"
        )
    destination_bin, destination_lib, *binaries = sys.argv[1:]
    os.makedirs(destination_bin, exist_ok=True)
    os.makedirs(destination_lib, exist_ok=True)

    copied: dict[str, str] = {}
    output_binaries: list[str] = []
    for binary in binaries:
        source = os.path.realpath(binary)
        output = os.path.join(destination_bin, os.path.basename(binary))
        shutil.copy2(source, output)
        os.chmod(output, 0o755)
        output_binaries.append(output)
        collect(source, destination_lib, copied)

    print(f"  vendored {len(copied)} unique dylib(s) for {len(binaries)} binary(s)")
    for name in copied:
        rewrite(os.path.join(destination_lib, name), is_lib=True)
    for output in output_binaries:
        rewrite(output, is_lib=False)

    for name in copied:
        verify_rewritten(os.path.join(destination_lib, name))
    for output in output_binaries:
        verify_rewritten(output)


if __name__ == "__main__":
    main()
