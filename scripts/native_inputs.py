#!/usr/bin/env python3
"""Print the pinned native-input recipe, or check required paths (never build/download)."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shlex

ROOT = Path(__file__).resolve().parents[1]
INPUTS = {
    "VOICEHUB_FFMPEG_ROOT": "ffmpeg-lgpl-mp3",
    "VOICEHUB_WHISPER_RUNTIME_ROOT": "whisper-runtime",
    "VOICEHUB_SNDFILE_RUNTIME_ROOT": "libsndfile-lean-macos14-arm64",
    "VOICEHUB_CORRESPONDING_SOURCE": "corresponding-source",
}
RUNTIME_PATHS = {
    "VOICEHUB_FFMPEG_ROOT": ("bin/ffmpeg", "bin/ffprobe", "lib", "SOURCE-VERSIONS", "BUILD-CONFIG", "SHA256SUMS"),
    "VOICEHUB_WHISPER_RUNTIME_ROOT": ("bin/whisper-cli", "bin/whisper-real", "lib", "SOURCE-COMMIT", "BUILD-CONFIG", "SHA256SUMS"),
    "VOICEHUB_SNDFILE_RUNTIME_ROOT": ("libsndfile_arm64.dylib", "SOURCE-VERSIONS", "BUILD-CONFIG", "SHA256SUMS"),
}


def source_archives(recipe: Path) -> dict[str, str]:
    """Read the current fetch script, not a second potentially stale source list."""
    archives = {}
    for line in recipe.read_text(encoding="utf-8").replace("\\\n", " ").splitlines():
        if not line.startswith("fetch "):
            continue
        fields = shlex.split(line)
        if len(fields) != 5 or len(fields[4]) != 64 or any(c not in "0123456789abcdef" for c in fields[4]):
            raise ValueError("unrecognized pinned fetch entry")
        name = fields[3]
        if Path(name).name != name or name in archives:
            raise ValueError("unsafe or duplicate source archive")
        archives[name] = fields[4]
    if not archives:
        raise ValueError("no pinned source archives found")
    return archives


def plan(root: Path) -> dict:
    root = root.resolve()
    base = root / "build/native-inputs"
    work = root / "build/native-work"
    env = {key: str(base / value) for key, value in INPUTS.items()}
    env.update(VOICEHUB_WHISPER_BUILD_ROOT=str(work / "whisper"),
               VOICEHUB_SNDFILE_BUILD_ROOT=str(work / "libsndfile"),
               VOICEHUB_MACOS_DEPLOYMENT_TARGET="14.0")
    return {"environment": env, "commands": [
        ["bash", "scripts/build-lgpl-ffmpeg.sh", str(work / "ffmpeg")],
        ["bash", "scripts/build-whisper-macos.sh"],
        ["bash", "scripts/build-libsndfile-macos.sh"],
        ["bash", "scripts/fetch-corresponding-source.sh", env["VOICEHUB_CORRESPONDING_SOURCE"]],
    ]}


def archive_hash(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_paths(environment: dict, archives: dict[str, str]) -> list[str]:
    """Presence + upstream archive hashes only; not a native-runtime/release proof."""
    issues = []
    for key, names in RUNTIME_PATHS.items():
        for name in names:
            path = Path(environment[key]) / name
            valid = path.is_dir() if name == "lib" else path.is_file() and path.stat().st_size > 0
            if not valid:
                issues.append(f"missing/empty: {path}")
    source = Path(environment["VOICEHUB_CORRESPONDING_SOURCE"])
    for name, expected in archives.items():
        path = source / name
        if not path.is_file():
            issues.append(f"missing: {path}")
        elif archive_hash(path) != expected:
            issues.append(f"SHA-256 mismatch: {path}")
    for name in ("SHA256SUMS", "BUILD-MATERIAL-SHA256SUMS", "build-material/README.md"):
        path = source / name
        if not path.is_file() or not path.stat().st_size:
            issues.append(f"missing/empty: {path}")
    return issues


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="read-only path/archive check; not runtime verification")
    parser.add_argument("--json", action="store_true", help="print recipe as JSON")
    args = parser.parse_args(argv)
    recipe = plan(ROOT)
    if args.check:
        issues = check_paths(recipe["environment"], source_archives(ROOT / "scripts/fetch-corresponding-source.sh"))
        print("\n".join(issues) if issues else "Required paths and upstream archive hashes OK; run runtime/release gates separately.")
        return 1 if issues else 0
    if args.json:
        print(json.dumps(recipe, indent=2))
    else:
        print("# Review first; this command only prints, never executes. See docs/NATIVE-INPUTS.md.")
        print(f"cd {shlex.quote(str(ROOT))}")
        for key, value in recipe["environment"].items():
            print(f"export {key}={shlex.quote(value)}")
        for command in recipe["commands"]:
            print(shlex.join(command))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
