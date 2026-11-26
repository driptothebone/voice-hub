#!/usr/bin/env python3
"""Hash-verified model asset installer used by bootstrap-models.sh."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile
import urllib.request

BUFFER_SIZE = 1024 * 1024
STAGING_BYTES = 512 * 1024 * 1024


def digest_file(path: Path) -> str:
    state = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(BUFFER_SIZE), b""):
            state.update(block)
    return state.hexdigest()


def is_default(asset: dict) -> bool:
    # Optional assets (large-v3-turbo) say "default": false and are installed
    # only when asked for by id. Entries without the key are defaults.
    return asset.get("default", True) is not False


def select_assets(manifest: dict, selector: str) -> list[dict]:
    prefixes = {"stt": ("whisper-",), "tts-assets": ("kokoro-",), "all": ("whisper-", "kokoro-")}
    return [
        asset for asset in manifest["assets"]
        if asset["id"].startswith(prefixes[selector]) and is_default(asset)
    ]


def select_asset_ids(manifest: dict, identifiers: list[str]) -> list[dict]:
    """Exact ids in the order given, each once. Optional assets are allowed;
    an unknown id raises KeyError naming every unknown id."""
    by_id = {asset["id"]: asset for asset in manifest["assets"]}
    unknown = [identifier for identifier in identifiers if identifier not in by_id]
    if unknown:
        raise KeyError(", ".join(unknown))
    selected: list[dict] = []
    for identifier in identifiers:
        if all(asset["id"] != identifier for asset in selected):
            selected.append(by_id[identifier])
    return selected


def nearest_existing(path: Path) -> Path:
    probe = path
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    return probe


def install_asset(asset: dict, root: Path, opener=urllib.request.urlopen, progress=None) -> str:
    destination = root / asset["install"]
    expected_size = int(asset["bytes"])
    expected_hash = asset["sha256"].lower()
    if destination.is_file() and destination.stat().st_size == expected_size:
        if digest_file(destination) == expected_hash:
            return f"verified existing {asset['id']}"
    destination.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=destination.name + ".", suffix=".part", dir=destination.parent
    )
    temporary = Path(temporary_name)
    try:
        copied = 0
        state = hashlib.sha256()
        with os.fdopen(descriptor, "wb") as output, opener(asset["url"], timeout=60) as response:
            if not response.geturl().startswith("https://"):
                raise RuntimeError(f"non-HTTPS redirect refused for {asset['id']}")
            while True:
                block = response.read(BUFFER_SIZE)
                if not block:
                    break
                copied += len(block)
                if copied > expected_size:
                    raise RuntimeError(f"size mismatch for {asset['id']}: expected {expected_size}, exceeded it")
                output.write(block)
                state.update(block)
                if progress is not None:
                    progress(copied, expected_size)
        if copied != expected_size:
            raise RuntimeError(f"size mismatch for {asset['id']}: expected {expected_size}, got {copied}")
        if state.hexdigest() != expected_hash:
            raise RuntimeError(f"SHA-256 mismatch for {asset['id']}")
        os.replace(temporary, destination)
        return f"activated verified {asset['id']}"
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise


def verify_asset(asset: dict, root: Path) -> str:
    destination = root / asset["install"]
    expected_size = int(asset["bytes"])
    expected_hash = asset["sha256"].lower()
    if not destination.is_file():
        raise RuntimeError(f"missing model asset {asset['id']}: {destination}")
    actual_size = destination.stat().st_size
    if actual_size != expected_size:
        raise RuntimeError(
            f"size mismatch for {asset['id']}: expected {expected_size}, got {actual_size}"
        )
    if digest_file(destination) != expected_hash:
        raise RuntimeError(f"SHA-256 mismatch for {asset['id']}")
    return f"verified existing {asset['id']}"


def stop_on_termination() -> None:
    """Turn SIGTERM (the app's cancel) into KeyboardInterrupt, so install_asset's
    cleanup removes the partial download instead of leaving a .part behind."""
    def interrupt(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)


def main() -> int:
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--stt", dest="selector", action="store_const", const="stt",
                       help="default Whisper assets (large-v3)")
    group.add_argument("--tts-assets", dest="selector", action="store_const", const="tts-assets",
                       help="default Kokoro assets")
    group.add_argument("--all", dest="selector", action="store_const", const="all",
                       help="every default asset")
    group.add_argument("--asset", dest="asset_ids", action="append", metavar="ID",
                       help="one exact asset id, optional ones included; repeat for more")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--plan", action="store_true")
    action.add_argument("--verify-only", action="store_true")
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--models-root", type=Path, required=True)
    args = parser.parse_args()

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    if manifest.get("schema") != 1:
        raise SystemExit("unsupported model manifest schema")
    if args.asset_ids:
        try:
            assets = select_asset_ids(manifest, args.asset_ids)
        except KeyError as unknown:
            parser.error(f"unknown model asset: {unknown.args[0]}")
        label = "--asset " + " ".join(asset["id"] for asset in assets)
    else:
        selector = args.selector or "stt"
        assets = select_assets(manifest, selector)
        label = f"--{selector}"
    if not assets:
        raise SystemExit("no verified assets selected")
    required = sum(int(asset["bytes"]) for asset in assets)
    for asset in assets:
        print(f"{asset['id']}: {asset['bytes']} bytes SHA-256 {asset['sha256']} -> {args.models_root / asset['install']}")
    print(f"Selected {label}: {required} bytes ({required / 1_000_000_000:.2f} GB).")
    if args.plan:
        print("Plan only: no download and no model-root mutation.")
        return 0
    if args.verify_only:
        for asset in assets:
            print(verify_asset(asset, args.models_root))
        print("Verified selected model assets without mutation.")
        return 0
    if shutil.disk_usage(nearest_existing(args.models_root)).free < required + STAGING_BYTES:
        raise SystemExit("insufficient free space for verified model setup")
    stop_on_termination()
    try:
        for asset in assets:
            last_bucket = -1

            def report_progress(copied: int, expected: int) -> None:
                nonlocal last_bucket
                bucket = copied // (64 * 1024 * 1024)
                if bucket != last_bucket or copied == expected:
                    last_bucket = bucket
                    print(f"progress {asset['id']} {copied} {expected}", flush=True)

            print(install_asset(asset, args.models_root, progress=report_progress), flush=True)
    except KeyboardInterrupt:
        print("Model setup cancelled; partial download removed.", file=sys.stderr)
        return 130
    print("Selected model setup complete.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
