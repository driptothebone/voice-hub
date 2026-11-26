#!/usr/bin/env python3
"""Strip known incidental wheel weights from a candidate, fail on new models.

Only call on the task-owned, in-bundle site-packages staging tree. Never on a
user's model store, global Python, or installed app. Native phonemizer data is
runtime data, not neural model weights.
"""
from pathlib import Path
import sys

KNOWN_WEIGHTS = (
    "piper/tashkeel/model.onnx",
    "piper/hebrew/nakdimon.onnx",
    "onnxruntime/datasets/logreg_iris.onnx",
    "onnxruntime/datasets/mul_1.onnx",
    "onnxruntime/datasets/sigmoid.onnx",
)


def is_model(root: Path, path: Path) -> bool:
    suffix = path.suffix.lower()
    # Top-level *.pth files are Python path-configuration files (site module),
    # not PyTorch checkpoints; a nested *.pth is treated as weights.
    if suffix == ".pth" and path.parent == root:
        return False
    return (suffix in {".onnx", ".pt", ".pth", ".safetensors", ".gguf"}
            or (path.name.startswith("ggml-") and suffix == ".bin"))


def strip(root: Path) -> list[str]:
    if root.is_symlink() or root.name != "site-packages" or not root.is_dir():
        raise ValueError("expected a real site-packages candidate directory")
    # Validate the entire plan before deleting anything. No symlink may redirect
    # a known path into source, an installed environment or a model store.
    for relative in KNOWN_WEIGHTS:
        path = root / relative
        if any(parent.is_symlink() for parent in [path, *path.parents]
               if parent == root or root in parent.parents):
            raise ValueError(f"symlink refused: {relative}")
        if path.exists() and not path.is_file():
            raise ValueError(f"not a regular file: {relative}")
    weights = [p for p in root.rglob("*") if p.is_file() and is_model(root, p)]
    unknown = [p.relative_to(root).as_posix() for p in weights
               if p.relative_to(root).as_posix() not in KNOWN_WEIGHTS]
    if unknown:
        raise ValueError("unreviewed model payload in runtime: " + ", ".join(sorted(unknown)))
    removed = []
    for relative in KNOWN_WEIGHTS:
        path = root / relative
        if path.exists():
            path.unlink()
            removed.append(relative)
    return removed


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: strip_runtime_models.py CANDIDATE_SITE_PACKAGES")
    for name in strip(Path(sys.argv[1])):
        print("removed incidental wheel model " + name)
