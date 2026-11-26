#!/usr/bin/env bash
# Export exactly one clean, allowlisted commit without Git provenance.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-}"
ALLOWLIST="$ROOT/scripts/public-source-allowlist.txt"

[ -n "$DEST" ] || { echo "usage: $0 /absolute/path/to/empty-export-directory" >&2; exit 2; }
case "$DEST" in /*) ;; *) echo "destination must be an absolute path" >&2; exit 2;; esac
[ -f "$ALLOWLIST" ] || { echo "missing public source allowlist" >&2; exit 2; }
[ -z "$(git -C "$ROOT" status --porcelain=v1 --untracked-files=all)" ] || {
  echo "refusing to export a dirty tree; commit one exact candidate first" >&2; exit 1; }
COMMIT="$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}')"

DEST="$(python3 - "$ROOT" "$DEST" <<'PY'
from pathlib import Path
import subprocess, sys
root = Path(sys.argv[1]).resolve()
destination = Path(sys.argv[2]).resolve(strict=False)
protected = {root}
for line in subprocess.check_output(
    ["git", "-C", str(root), "worktree", "list", "--porcelain"], text=True
).splitlines():
    if line.startswith("worktree "):
        protected.add(Path(line[9:]).resolve())
for option in ("--absolute-git-dir", "--git-common-dir"):
    value = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "--path-format=absolute", option], text=True
    ).strip()
    protected.add(Path(value).resolve())
for base in protected:
    if destination == base or base in destination.parents:
        raise SystemExit("destination is inside a Git repository or worktree, or Git metadata")
for ancestor in (destination, *destination.parents):
    if (ancestor / ".git").exists():
        raise SystemExit("destination is inside a Git repository or worktree, or Git metadata")
if destination.exists():
    if not destination.is_dir():
        raise SystemExit("destination exists and is not a directory")
    if any(destination.iterdir()):
        raise SystemExit("destination exists and is not empty")
print(destination)
PY
)" || exit 1

python3 - "$ROOT" "$COMMIT" "$ALLOWLIST" "$DEST" <<'PY'
from pathlib import Path, PurePosixPath
from io import BytesIO
import hashlib, os, subprocess, sys, tarfile
root, commit, allowlist, destination = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), Path(sys.argv[4])
allowed = [line.strip() for line in allowlist.read_text(encoding="utf-8").splitlines()
           if line.strip() and not line.lstrip().startswith("#")]
if len(allowed) != len(set(allowed)):
    raise SystemExit("allowlist contains a duplicate path")
if any(PurePosixPath(path).is_absolute() or ".." in PurePosixPath(path).parts for path in allowed):
    raise SystemExit("allowlist contains an unsafe path")
raw = subprocess.check_output(["git", "-C", str(root), "ls-tree", "-rz", commit, "--", *allowed])
entries = {}
for record in raw.split(b"\0"):
    if not record:
        continue
    metadata, name = record.split(b"\t", 1)
    mode, kind, object_id = metadata.decode("ascii").split()
    entries[name.decode("utf-8")] = (mode, kind, object_id)
missing = sorted(set(allowed) - set(entries))
if missing:
    raise SystemExit("allowlist path is missing from frozen commit: " + ", ".join(missing))
for path, (mode, kind, object_id) in entries.items():
    if kind != "blob":
        raise SystemExit(f"allowlist path is not a file or symlink: {path}")
    if mode == "120000":
        target = subprocess.check_output(["git", "-C", str(root), "cat-file", "blob", object_id]).decode("utf-8")
        candidate = PurePosixPath(path).parent / target
        if PurePosixPath(target).is_absolute() or ".." in candidate.parts:
            raise SystemExit(f"unsafe symlink in allowlist: {path}")
archive = subprocess.check_output(["git", "-C", str(root), "archive", "--format=tar", commit, "--", *allowed])
with tarfile.open(fileobj=BytesIO(archive), mode="r:") as bundle:
    members = bundle.getmembers()
    leaves = {member.name for member in members if member.isfile() or member.issym()}
    if leaves != set(allowed):
        missing_export = sorted(set(allowed) - leaves)
        extra_export = sorted(leaves - set(allowed))
        raise SystemExit(f"archive path mismatch; missing={missing_export}, extra={extra_export}")
    destination.mkdir(parents=True, exist_ok=True)
    for member in members:
        output = destination / member.name
        if member.isdir():
            output.mkdir(parents=True, exist_ok=True)
            continue
        output.parent.mkdir(parents=True, exist_ok=True)
        if member.isfile():
            source = bundle.extractfile(member)
            if source is None:
                raise SystemExit(f"cannot extract {member.name}")
            output.write_bytes(source.read())
            output.chmod(member.mode & 0o777)
        elif member.issym():
            os.symlink(member.linkname, output)
        else:
            raise SystemExit(f"unsupported archive member type: {member.name}")
actual = {path.relative_to(destination).as_posix() for path in destination.rglob("*")
          if path.is_file() or path.is_symlink()}
if actual != set(allowed):
    raise SystemExit("exported filesystem does not exactly match the allowlist")
manifest = destination / "SOURCE-MANIFEST.sha256"
with manifest.open("w", encoding="utf-8") as output:
    for relative in sorted(allowed):
        path = destination / relative
        data = os.readlink(path).encode("utf-8") if path.is_symlink() else path.read_bytes()
        output.write(f"{hashlib.sha256(data).hexdigest()}  {relative}\n")
PY
python3 "$DEST/scripts/audit-public-tree.py" --strict "$DEST"
# Validate the actual exported tree. Build artifacts stay outside the snapshot.
CHECK="$(mktemp -d "${TMPDIR:-/tmp}/voicehub-export-check.XXXXXXXX")"
trap 'rm -rf "$CHECK"' EXIT
(cd "$DEST/VoiceHub" && swift build --disable-sandbox --scratch-path "$CHECK/build" &&
 swift test --disable-sandbox --scratch-path "$CHECK/build")
printf 'Public source snapshot exported to %s\n' "$DEST"
printf 'No Git metadata, SOURCE-COMMIT, or private commit SHA was copied.\n'
