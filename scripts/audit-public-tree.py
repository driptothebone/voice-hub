#!/usr/bin/env python3
"""Fail when an exported public source snapshot contains private or non-public artifacts.

This audits the public tree only: the export made by
scripts/export-public-snapshot.sh (which runs this audit with --strict) or a
checkout of the public repository. The private source checkout legitimately
holds private, export-ignored files (CLAUDE.md, IDEAS.md, ...), so a tree audit
there is refused with exit code 2 and a pointer to the export instead of
reporting those files as leaks. --git-metadata still works on any repository.
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import plistlib
import pwd
import re
import subprocess
from pathlib import Path


def tracked_files(root: Path) -> list[Path]:
    try:
        git_root = Path(subprocess.check_output(
            ["git", "-C", str(root), "rev-parse", "--show-toplevel"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()).resolve()
        if git_root != root.resolve():
            raise subprocess.CalledProcessError(1, "git root differs from audit root")
        output = subprocess.check_output(
            ["git", "-C", str(root), "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            stderr=subprocess.DEVNULL
        )
        return sorted(root / item.decode() for item in output.split(b"\0") if item)
    except (OSError, subprocess.CalledProcessError):
        return sorted(
            path for path in root.rglob("*")
            if (path.is_file() or path.is_symlink()) and ".git" not in path.parts
        )


EXPORT_COMMAND = "scripts/export-public-snapshot.sh /absolute/path/to/empty-export-directory"


def private_checkout_markers(root: Path) -> list[str]:
    """Return tracked export-ignored paths when ``root`` is the private source checkout.

    ``git archive`` drops ``export-ignore`` paths, so an export never carries
    them, and the export (not the checkout) carries SOURCE-MANIFEST.sha256. A
    Git work tree rooted at ``root`` with no manifest and with tracked
    export-ignored paths is therefore the private checkout, not a public tree.
    """
    if (root / "SOURCE-MANIFEST.sha256").exists():
        return []
    try:
        git_root = Path(subprocess.check_output(
            ["git", "-C", str(root), "rev-parse", "--show-toplevel"],
            stderr=subprocess.DEVNULL, text=True,
        ).strip()).resolve()
        if git_root != root.resolve():
            return []
        tracked = subprocess.check_output(
            ["git", "-C", str(root), "ls-files", "--cached", "-z"], stderr=subprocess.DEVNULL)
        if not tracked:
            return []
        attributes = subprocess.check_output(
            ["git", "-C", str(root), "check-attr", "-z", "--stdin", "export-ignore"],
            input=tracked, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        return []
    # -z output is NUL-separated triples: path, attribute, value.
    fields = attributes.decode("utf-8", "replace").split("\0")
    return sorted({
        fields[index] for index in range(0, len(fields) - 2, 3)
        if fields[index + 2] not in {"unspecified", "unset"}
    })


def contains_macos_home_path(value: str) -> bool:
    """Detect absolute macOS home paths without self-triggering this auditor."""
    return ("/" + "users/") in value.lower()


def contains_linux_home_path(value: str) -> bool:
    """Detect absolute Linux user homes without matching URL path components."""
    lowered = value.lower()
    for marker in ("/" + "home/", "/" + "root/"):
        start = 0
        while (index := lowered.find(marker, start)) >= 0:
            if index == 0 or lowered[index - 1] not in "abcdefghijklmnopqrstuvwxyz0123456789:/":
                return True
            start = index + 1
    return False


def contains_private_ipv4_address(value: str) -> bool:
    return re.search(
        r"\b(?:10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|"
        r"172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2})\b",
        value,
    ) is not None


def contains_private_ipv6_address(value: str) -> bool:
    pattern = re.compile(
        r"(?<![0-9a-f:])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}"
        r"(?:%[a-z0-9_.-]+)?(?![0-9a-f:])",
        flags=re.IGNORECASE,
    )
    for match in pattern.finditer(value):
        token = match.group(0).split("%", 1)[0]
        try:
            address = ipaddress.ip_address(token)
        except ValueError:
            continue
        if address.version != 6 or address.is_loopback or address.is_unspecified:
            continue
        first, second = address.packed[0], address.packed[1]
        # A network CIDR in the public API specification is not a machine's
        # address. Keep this exception exact; host IPs in these ranges still fail.
        documented_ranges = {"fc00::/7", "fe80::/10", "fd7a:115c:a1e0::/48"}
        remainder = value[match.start():].lower()
        if any(remainder.startswith(cidr) and
               (len(remainder) == len(cidr) or not remainder[len(cidr)].isalnum())
               for cidr in documented_ranges):
            continue
        if first & 0xFE == 0xFC or (first == 0xFE and second & 0xC0 == 0x80):
            return True
    return False


DEFAULT_DENYLIST = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".config/tic-tools/privacy-denylist.txt"
PERSONAL_EMAIL = re.compile(r"(?<![\w.+-])[\w.+-]+@[\w.-]+\.[a-z]{2,}(?![\w.-])", re.I)
# Apple scale-suffixed asset names ("icon_16x16@2x.png") match the address
# pattern but are file names, not addresses.
SCALED_ASSET_NAME = re.compile(r"@\d+x\.(?:png|jpe?g|pdf|tiff?|heic)$", re.I)


def license_text(path: str) -> bool:
    parts = path.lower().split("/")
    return ("licenses" in parts or "third-party-notices" in path.lower()
            or Path(path).name.lower() in {"license", "licence"}
            or "-license." in path.lower() or "-ofl." in path.lower())


def denylist_matches(value: str, terms: list[str]):
    for index, term in enumerate(terms, 1):
        pattern = r"(?<!\w)" + re.escape(term) + r"(?!\w)"
        if re.search(pattern, value, re.I):
            yield index


def git_metadata_failures(root: Path) -> list[str]:
    output = subprocess.check_output(
        ["git", "-C", str(root), "log", "--all", "--format=%H%x00%an%x00%ae%x00%cn%x00%ce%x00"],
        stderr=subprocess.DEVNULL).decode("utf-8", "replace")
    failures = []
    records = output.strip("\n\0").split("\n") if output.strip("\n\0") else []
    for record in records:
        fields = record.strip("\0").split("\0")
        if len(fields) != 5:
            continue
        sha, author, author_email, committer, committer_email = fields
        for role, name, email in (("author", author, author_email), ("committer", committer, committer_email)):
            address = email.lower()
            # The public snapshot has its own publishing identity. A GitHub
            # no-reply address alone is not proof that an identity is public.
            if (name.lower(), address) != ("driptothebone", "213685116+driptothebone@users.noreply.github.com"):
                failures.append(f"git metadata {sha[:12]} {role}: disallowed identity (name/email masked)")
    return sorted(set(failures))


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Audit an exported public source snapshot (not the private checkout).")
    parser.add_argument("root", nargs="?", default=Path(__file__).resolve().parents[1], type=Path)
    parser.add_argument(
        "--policy", type=Path,
        help="optional local-only newline-delimited denylist (never include it in the snapshot)",
    )
    parser.add_argument("--strict", action="store_true", help="require the external denylist")
    parser.add_argument("--git-metadata", action="store_true", help="audit all refs' author/committer identities only")
    args = parser.parse_args()
    root = args.root.resolve()
    if args.git_metadata:
        try:
            failures = git_metadata_failures(root)
        except (OSError, subprocess.CalledProcessError):
            print("cannot read git metadata")
            return 2
        for failure in failures:
            print(failure)
        print(f"git metadata: {len(failures)} disallowed role(s)")
        return 1 if failures else 0
    markers = private_checkout_markers(root)
    if markers:
        shown = ", ".join(markers[:5]) + (", ..." if len(markers) > 5 else "")
        print("audit-public-tree.py audits an exported public snapshot, not the private checkout.")
        print(f"This tree is a Git checkout with export-ignored private files ({shown}),")
        print("which are expected here and stripped by the export. Nothing was audited.")
        print(f"Run instead: {EXPORT_COMMAND}")
        print("(it exports the allowlist and runs this audit with --strict on the export).")
        return 2
    files = tracked_files(root)
    failures: list[str] = []

    policy_path = args.policy or Path(os.environ.get("TIC_PRIVACY_DENYLIST", DEFAULT_DENYLIST))
    policy_fragments: list[str] = []
    try:
        policy_fragments = [line.strip() for line in policy_path.read_text(encoding="utf-8").splitlines()
                            if line.strip() and not line.lstrip().startswith("#")]
    except OSError:
        print("WARNING: external privacy denylist unavailable (set TIC_PRIVACY_DENYLIST)")
        if args.strict or args.policy:
            return 2
    if not policy_fragments:
        print("WARNING: external privacy denylist has no active terms")
        if args.strict or args.policy:
            return 2

    forbidden_paths = {
        ".claude/settings.json",
        ".claude/skills/session/SKILL.md",
        ".claude/hooks/block-mini-and-net-deploy.py",
        "IDEAS.md",
        "CLAUDE.md",
        "SESSION.md",
        "scripts/deploy-patch-in-place.sh",
    }
    public_forbidden_fragments = [
        "en_us-" + "lessac-medium",
        "chatter" + "box",
    ]
    allowed_font = "VoiceHub/Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf"
    allowed_font_sha256 = "7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b"
    # README images: reviewed, metadata-stripped PNGs pinned by exact bytes.
    allowed_images = {
        "docs/images/voice-hub-header.png": "9a1e362eae97a5e5ce68f6502ef33f8c164be83ab7b893c37763925c385085cd",
        "docs/images/voice-hub-retro.png": "392558fdcab1fc175ad3adea982725c8ac61a5e13f34a5da592404db279cda62",
        "docs/images/voice-hub-retro-popover.png": "fa267cd08ed97c1f3186cbe8bbc94bd6c233aae431a2ffa9e0c209130b4bc6ab",
        "docs/images/voice-hub-standard-popover.png": "ff68fd2a6be7e3af8f58885f10da9696a890e3011a179ec978d4811a3db92423",
        "docs/images/voice-hub-retro-settings-macros.png": "ced87b479d320a90ddbe31cb202c4e1614a294681d63dbd75823c274f0f45d34",
    }
    forbidden_suffixes = {
        ".app", ".dmg", ".onnx", ".bin", ".wav", ".mp3", ".ogg",
        ".whl", ".pyc", ".sqlite", ".db", ".log", ".zip", ".pem",
        ".p12", ".mobileprovision", ".provisionprofile",
    }

    allowlist_path = root / "scripts/public-source-allowlist.txt"
    if allowlist_path.is_file():
        allowed = {
            line.strip() for line in allowlist_path.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }
        actual = {
            path.relative_to(root).as_posix() for path in files
            if path.relative_to(root).as_posix() != "SOURCE-MANIFEST.sha256"
        }
        if actual != allowed:
            failures.append(
                f"public path set differs from allowlist; missing={sorted(allowed - actual)}, "
                f"extra={sorted(actual - allowed)}"
            )

    manifest_path = root / "SOURCE-MANIFEST.sha256"
    if manifest_path.is_file():
        manifest_entries: dict[str, str] = {}
        for line in manifest_path.read_text(encoding="utf-8").splitlines():
            match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
            if not match or match.group(2) in manifest_entries:
                failures.append("SOURCE-MANIFEST.sha256 is malformed or contains duplicates")
                break
            manifest_entries[match.group(2)] = match.group(1)
        expected_paths = {
            path.relative_to(root).as_posix() for path in files if path != manifest_path
        }
        if set(manifest_entries) != expected_paths:
            failures.append("SOURCE-MANIFEST.sha256 path set does not match the public tree")
        for relative, expected in manifest_entries.items():
            path = root / relative
            if not (path.is_file() or path.is_symlink()):
                continue
            data = os.readlink(path).encode("utf-8") if path.is_symlink() else path.read_bytes()
            if hashlib.sha256(data).hexdigest() != expected:
                failures.append(f"SOURCE-MANIFEST.sha256 digest mismatch: {relative}")

    for path in files:
        relative = path.relative_to(root).as_posix()
        if (relative in forbidden_paths or relative.startswith((".claude/", ".hermes/"))
                or "/.hermes/" in relative or "/__pycache__/" in relative):
            failures.append(f"private artifact is tracked: {relative}")
        relative_lower = relative.lower()
        if any(part in {".build", "dist", "models", "runtime", "venv", ".venv", "__pycache__"}
               for part in Path(relative).parts):
            failures.append(f"generated/runtime directory is tracked: {relative}")
        if path.suffix.lower() in forbidden_suffixes:
            failures.append(f"generated/runtime artifact is tracked: {relative}")
        for fragment in public_forbidden_fragments:
            if fragment in relative_lower:
                failures.append(f"retired/non-public term in path: {relative}")
        for index in denylist_matches(relative, policy_fragments):
            failures.append(f"{relative}:0: denylist term #{index} in path")
        if path.is_symlink():
            try:
                target = os.readlink(path)
                resolved = (path.parent / target).resolve()
                resolved.relative_to(root)
            except (OSError, ValueError):
                failures.append(f"unsafe symlink in {relative}")
                continue
            if Path(target).is_absolute():
                failures.append(f"unsafe symlink in {relative}")
            target_lower = target.lower()
            if contains_macos_home_path(target_lower):
                failures.append(f"absolute macOS user path in symlink {relative}")
            if contains_linux_home_path(target_lower):
                failures.append(f"absolute Linux user path in symlink {relative}")
            if (contains_private_ipv4_address(target_lower)
                    or contains_private_ipv6_address(target_lower)):
                failures.append(f"private-network address in symlink: {relative}")
            for fragment in public_forbidden_fragments:
                if fragment in target_lower:
                    failures.append(f"retired/non-public term in symlink: {relative}")
            for index in denylist_matches(target, policy_fragments):
                failures.append(f"{relative}:0: denylist term #{index} in symlink")
            continue
        try:
            data = path.read_bytes()
        except OSError as error:
            failures.append(f"cannot read {relative}: {error}")
            continue
        if len(data) > 5_000_000:
            failures.append(f"large source artifact is tracked: {relative} ({len(data)} bytes)")
        if relative == allowed_font:
            # The only additional binary in the public source tree is the
            # reviewed OFL font. Require its exact vendor bytes, not just .ttf.
            if hashlib.sha256(data).hexdigest() != allowed_font_sha256:
                failures.append(f"font digest mismatch: {relative}")
            continue
        if relative in allowed_images:
            if hashlib.sha256(data).hexdigest() != allowed_images[relative]:
                failures.append(f"image digest mismatch: {relative}")
            continue
        if b"\0" in data[:8192] and path.suffix.lower() != ".icns":
            failures.append(f"binary source artifact is tracked: {relative}")
            continue
        decoded = data.decode("utf-8", "replace")
        text = decoded.lower()
        if contains_macos_home_path(text):
            failures.append(f"absolute macOS user path in {relative}")
        if contains_linux_home_path(text):
            failures.append(f"absolute Linux user path in {relative}")
        if re.search(r"\b[a-z]:[\\/]users[\\/]", text, flags=re.IGNORECASE):
            failures.append(f"absolute Windows user path in {relative}")
        if contains_private_ipv4_address(text):
            failures.append(f"private-network address in {relative}")
        if contains_private_ipv6_address(text):
            failures.append(f"private-network address in {relative}")
        if re.search(r"-----begin (?:[a-z0-9 ]+ )?private key-----", text):
            failures.append(f"private key material in {relative}")
        for stale_identifier in ("com." + "local.voiceapp", "com." + "local.voicehub"):
            if stale_identifier in text:
                failures.append(f"stale private bundle identifier in {relative}")
        if re.search(r"\b(?:gh[pousr]_[a-z0-9]{20,}|akia[0-9a-z]{16}|sk-live-[a-z0-9_-]{12,})\b", text):
            failures.append(f"possible credential in {relative}")

        quoted_credential_pattern = re.compile(
            r"(?im)\b(?:api[_-]?key|password|passwd|secret|token)\b"
            r"\s*[:=]\s*[\"']([^\"'\r\n]{16,})[\"']"
        )
        env_credential_pattern = re.compile(
            r"(?m)\bVOICEHUB_TOKEN\b\s*=\s*(?:[\"']([^\"'\r\n]{16,})[\"']|([^\s#\r\n]{16,}))"
        )
        placeholders = ("choose", "replace", "example", "your-", "dummy", "redacted", "placeholder")
        matches = list(quoted_credential_pattern.finditer(decoded)) + list(env_credential_pattern.finditer(decoded))
        for match in matches:
            groups = match.groups()
            value = next((group for group in groups if group), "").strip().lower()
            if value and not any(marker in value for marker in placeholders):
                failures.append(f"possible credential in {relative}")
                break
        for fragment in public_forbidden_fragments:
            if fragment in text:
                failures.append(f"retired/non-public term in {relative}")
        for line_no, line in enumerate(decoded.splitlines(), 1):
            for index in denylist_matches(line, policy_fragments):
                failures.append(f"{relative}:{line_no}: denylist term #{index} from external policy")
            if not license_text(relative):
                for match in PERSONAL_EMAIL.finditer(line):
                    address = match.group().lower()
                    if SCALED_ASSET_NAME.search(address):
                        continue
                    domain = address.rsplit("@", 1)[-1]
                    if domain not in {"example.com", "example.org", "example.net", "example.invalid", "example.test"} and not address.endswith("@users.noreply.github.com"):
                        failures.append(f"{relative}:{line_no}: personal email (masked)")

    pyproject = (root / "pyproject.toml").read_text(encoding="utf-8")
    if 'version = "1.6.65"' not in pyproject:
        failures.append("pyproject.toml must publish version 1.6.65")
    if not re.search(r'(?m)^license\s*=\s*"MIT"\s*$', pyproject):
        failures.append("pyproject.toml must declare the MIT project license")
    if re.search(r"(?i)linux", pyproject):
        failures.append("pyproject.toml must describe the macOS release only (it mentions Linux)")

    app_info_path = root / "VoiceHub/Info-Voice.plist"
    if app_info_path.is_file():
        with app_info_path.open("rb") as handle:
            app_info = plistlib.load(handle)
        if app_info.get("CFBundleIdentifier") != "com.driptothebone.voicehub":
            failures.append("macOS source bundle identifier must be com.driptothebone.voicehub")
        if (app_info.get("CFBundleShortVersionString"), app_info.get("CFBundleVersion")) != ("1.6.65", "1.6.65"):
            failures.append("macOS source bundle version must be 1.6.65")

    model_manifest_path = root / "scripts/model-manifest.json"
    if model_manifest_path.is_file():
        model_manifest = json.loads(model_manifest_path.read_text(encoding="utf-8"))
        for asset in model_manifest.get("assets", []):
            if not str(asset.get("url", "")).startswith("https://"):
                failures.append(f"model URL is not HTTPS: {asset.get('id')}")
            if "/resolve/main/" in str(asset.get("url", "")):
                failures.append(f"model URL uses mutable main revision: {asset.get('id')}")
            if not re.fullmatch(r"[0-9a-f]{64}", str(asset.get("sha256", ""))):
                failures.append(f"model digest is not a SHA-256: {asset.get('id')}")

    if failures:
        print("Public snapshot audit FAILED:")
        for failure in sorted(set(failures)):
            print(f"- {failure}")
        return 1
    print(f"Public snapshot audit passed: {len(files)} source files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
