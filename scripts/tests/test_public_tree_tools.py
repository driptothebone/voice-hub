from __future__ import annotations

import json
import importlib.util
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
import shutil
import stat
from pathlib import Path


AUDIT_PATH = Path(__file__).resolve().parents[1] / "audit-public-tree.py"
REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
# A public snapshot (scripts/export-public-snapshot.sh) carries this manifest and
# omits private-only files that are not on its allowlist. Only there may those
# files be absent; the private tree must still have them.
PUBLIC_EXPORT = (REPOSITORY_ROOT / "SOURCE-MANIFEST.sha256").is_file()


def omitted_from_public_export(relative: str) -> bool:
    return PUBLIC_EXPORT and not (REPOSITORY_ROOT / relative).exists()
SPEC = importlib.util.spec_from_file_location("audit_public_tree", AUDIT_PATH)
assert SPEC and SPEC.loader
AUDIT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(AUDIT)


class PublicTreeAuditTests(unittest.TestCase):
    def run_audit(
        self, files: dict[str, str | bytes], policy: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        root = base / "candidate"
        root.mkdir()
        (root / "pyproject.toml").write_text(
            '[project]\nversion = "1.6.65"\nlicense = "MIT"\n', encoding="utf-8")
        for name, content in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(content, bytes):
                path.write_bytes(content)
            else:
                path.write_text(content, encoding="utf-8")
        command = [sys.executable, str(AUDIT_PATH)]
        if policy is not None:
            policy_path = base / "local-policy.txt"
            policy_path.write_text(policy, encoding="utf-8")
            command.extend(["--policy", str(policy_path)])
        command.append(str(root))
        return subprocess.run(
            command,
            check=False, capture_output=True, text=True)

    def test_nested_export_ignored_by_ancestor_git_is_still_scanned(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            parent = Path(temporary)
            subprocess.run(["git", "init", "-q", str(parent)], check=True)
            (parent / ".gitignore").write_text("export/\n", encoding="utf-8")
            export = parent / "export"
            export.mkdir()
            candidate = export / "README.md"
            candidate.write_text("public snapshot\n", encoding="utf-8")

            self.assertEqual(AUDIT.tracked_files(export), [candidate])

    def test_absolute_symlink_target_fails_the_audit(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "pyproject.toml").write_text(
                '[project]\nversion = "1.6.65"\nlicense = "MIT"\n',
                encoding="utf-8",
            )
            target = "/" + "Users/example/private-model.bin"
            os.symlink(target, root / "model-link")

            result = subprocess.run(
                [sys.executable, str(AUDIT_PATH), str(root)],
                check=False,
                capture_output=True,
                text=True,
            )

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unsafe symlink", result.stdout)

    def test_high_confidence_credentials_fail_the_audit(self) -> None:
        token_name = "VOICEHUB_" + "TOKEN"
        api_name = "api_" + "key"
        result = self.run_audit({
            "config.env": f"{token_name}=production-9f3b7a1c5e8d2a4f\n",
            "settings.py": f'{api_name}="sk-' + 'live-1234567890abcdef"\n',
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("possible credential", result.stdout)

    def test_private_key_material_fails_the_audit(self) -> None:
        marker = "BEGIN " + "PRIVATE KEY"
        result = self.run_audit({"signing.pem": f"-----{marker}-----\nmaterial\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("private key", result.stdout)

    def test_documented_placeholder_token_is_allowed(self) -> None:
        token_name = "VOICEHUB_" + "TOKEN"
        result = self.run_audit({"README.md": f"{token_name}='choose-a-long-random-token'\n"})
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_external_policy_is_applied_without_shipping_its_terms(self) -> None:
        result = self.run_audit(
            {"README.md": "contains private-codename\n"},
            policy="private-codename\n",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("external policy", result.stdout)

    def test_private_identity_policy_word_boundaries_and_email(self) -> None:
        email = "person@" + "fictional-labs.net"
        result = self.run_audit({"README.md": f"Alex Example\nnotAlex Examplemore\ncontact: {email}\n",
                                 "Alex Example.txt": "plain\n", "licenses/UPSTREAM.txt": f"{email}\n"},
                                policy="# ignored\nAlex Example\n")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("README.md:1: denylist term #1", result.stdout)
        self.assertIn("Alex Example.txt:0: denylist term #1", result.stdout)
        self.assertIn("README.md:3: personal email", result.stdout)
        self.assertNotIn("UPSTREAM.txt:1: personal email", result.stdout)
        self.assertNotIn("Alex Examplemore", result.stdout)

    def test_scaled_asset_file_names_are_not_email_addresses(self) -> None:
        email = "person@" + "fictional-labs.net"
        result = self.run_audit({"Icon.swift": '("icon_16x16@2x.png", 32), ("icon_512x512@2x.png", 1024)\n'})
        self.assertEqual(result.returncode, 0, result.stdout)
        result = self.run_audit({"README.md": f"contact: {email}\n"})
        self.assertIn("README.md:1: personal email", result.stdout)

    def test_missing_policy_fails_strict_and_metadata_rejects_unapproved_identity(self) -> None:
        result = self.run_audit({"README.md": "clean\n"})
        self.assertEqual(result.returncode, 0, result.stdout)
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, TIC_PRIVACY_DENYLIST=str(Path(directory) / "absent"))
            # A clean non-Git tree, so the result is the policy check's alone
            # (the private checkout itself is refused before any policy check).
            clean = Path(directory) / "clean"
            clean.mkdir()
            (clean / "pyproject.toml").write_text(
                '[project]\nversion = "1.6.52"\nlicense = "MIT"\n', encoding="utf-8")
            strict = subprocess.run([sys.executable, str(AUDIT_PATH), "--strict", str(clean)],
                                    capture_output=True, text=True, env=env)
            self.assertEqual(strict.returncode, 2)
            self.assertIn("external privacy denylist unavailable", strict.stdout)
            repo = Path(directory) / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            (repo / "a").write_text("a")
            subprocess.run(["git", "-C", str(repo), "add", "a"], check=True)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=Fixture Person",
                            "-c", "user.email=fixture@example.org", "commit", "-qm", "fixture"], check=True)
            audit = subprocess.run([sys.executable, str(AUDIT_PATH), "--git-metadata", str(repo)],
                                   capture_output=True, text=True, env=env)
            self.assertEqual(audit.returncode, 1, audit.stdout)
            self.assertIn("git metadata", audit.stdout)
            self.assertNotIn("fixture@example.org", audit.stdout)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=Fixture Person",
                            "-c", "user.email=12345+fixture@users.noreply.github.com",
                            "commit", "--amend", "--reset-author", "-qm", "fixture"], check=True)
            audit = subprocess.run([sys.executable, str(AUDIT_PATH), "--git-metadata", str(repo)],
                                   capture_output=True, text=True, env=env)
            self.assertEqual(audit.returncode, 1, audit.stdout)
            self.assertIn("git metadata: 2 disallowed role(s)", audit.stdout)
            self.assertNotIn("12345+fixture@users.noreply.github.com", audit.stdout)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=driptothebone",
                            "-c", "user.email=213685116+driptothebone@users.noreply.github.com",
                            "commit", "--amend", "--reset-author", "-qm", "fixture"], check=True)
            audit = subprocess.run([sys.executable, str(AUDIT_PATH), "--git-metadata", str(repo)],
                                   capture_output=True, text=True, env=env)
            self.assertEqual(audit.returncode, 0, audit.stdout)

    def test_public_agent_guide_is_allowed(self) -> None:
        result = self.run_audit({"AGENTS.md": "# Agent guide\nSee docs/AGENT-SETUP.md.\n"})
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_private_workflow_artifacts_are_rejected(self) -> None:
        for relative in ("CLAUDE.md", "SESSION.md", "IDEAS.md", ".claude/settings.local.json"):
            with self.subTest(relative=relative):
                result = self.run_audit({relative: "private working notes\n"})
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(f"private artifact is tracked: {relative}", result.stdout)

    def test_auditor_scans_its_own_source(self) -> None:
        result = self.run_audit({
            "scripts/audit-public-tree.py": AUDIT_PATH.read_text(encoding="utf-8"),
        })
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_private_network_addresses_and_binary_models_fail(self) -> None:
        private_address = "192.168." + "50.9"
        result = self.run_audit({
            "README.md": f"server={private_address}\n",
            "model.onnx": b"\0model",
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("private-network address", result.stdout)
        self.assertIn("generated/runtime artifact", result.stdout)

    def test_only_reviewed_font_bytes_are_allowed_as_binary_source(self) -> None:
        font_path = "VoiceHub/Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf"
        font = (REPOSITORY_ROOT / font_path).read_bytes()
        accepted = self.run_audit({font_path: font})
        self.assertEqual(accepted.returncode, 0, accepted.stdout)
        rejected = self.run_audit({font_path: font + b"tampered"})
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("font digest mismatch", rejected.stdout)
        other = self.run_audit({"other.ttf": font})
        self.assertNotEqual(other.returncode, 0)
        self.assertIn("binary source artifact", other.stdout)

    def test_linux_home_paths_fail_without_an_external_policy(self) -> None:
        home_path = "/" + "home/example/private/model"
        root_path = "/" + "root/private/config"
        result = self.run_audit({"README.md": f"{home_path}\n{root_path}\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("absolute Linux user path", result.stdout)

    def test_pyproject_that_mentions_linux_fails(self) -> None:
        result = self.run_audit({"pyproject.toml": (
            '[project]\nname = "voicehub-linux"\nversion = "1.6.65"\nlicense = "MIT"\n'
        )})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("macOS release only", result.stdout)

    def test_private_ipv6_addresses_fail_without_blocking_generic_addresses(self) -> None:
        unique_local = "fd12" + ":3456::9"
        link_local = "fe80" + "::1234"
        result = self.run_audit({"README.md": f"{unique_local}\n{link_local}\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("private-network address", result.stdout)

        allowed = self.run_audit({"README.md": "::\n::1\n0.0.0.0\n127.0.0.1\n"})
        self.assertEqual(allowed.returncode, 0, allowed.stdout)

    def test_documented_ipv6_network_ranges_are_not_host_addresses(self) -> None:
        ranges = "fc00::/7 fe80::/10 fd7a:115c:a1e0::/48"
        allowed = self.run_audit({"README.md": ranges})
        self.assertEqual(allowed.returncode, 0, allowed.stdout)
        rejected = self.run_audit({"README.md": "fd7a:115c:" + "a1e0::1"})
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("private-network address", rejected.stdout)

    def test_private_ipv6_in_contained_relative_symlink_target_fails(self) -> None:
        for address in ("fd12" + ":3456::9", "fe80" + "::1234"):
            with self.subTest(address=address), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "pyproject.toml").write_text(
                    '[project]\nversion = "1.6.65"\nlicense = "MIT"\n',
                    encoding="utf-8",
                )
                target = root / address / "model"
                target.parent.mkdir()
                target.write_text("public\n", encoding="utf-8")
                os.symlink(f"{address}/model", root / "model-link")
                result = subprocess.run(
                    [sys.executable, str(AUDIT_PATH), str(root)],
                    check=False, capture_output=True, text=True,
                )
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("private-network address", result.stdout)


class PackagedHelperContractTests(unittest.TestCase):
    def test_release_version_metadata_is_consistent(self) -> None:
        pyproject = (REPOSITORY_ROOT / "pyproject.toml").read_text(encoding="utf-8")
        version_match = re.search(r'(?m)^version\s*=\s*"([^"]+)"$', pyproject)
        self.assertIsNotNone(version_match)
        assert version_match is not None
        expected_version = version_match.group(1)

        # The Linux server reports Info-Voice.plist's version (checked below).
        for relative in ("VoiceHub/Info.plist", "VoiceHub/Info-Voice.plist"):
            if relative == "VoiceHub/Info.plist" and omitted_from_public_export(relative):
                continue
            with (REPOSITORY_ROOT / relative).open("rb") as handle:
                plist = plistlib.load(handle)
            self.assertEqual(plist["CFBundleShortVersionString"], expected_version)
            self.assertEqual(plist["CFBundleVersion"], expected_version)

        for relative in ("VoiceHub/Xcode/VoiceHub-Info.plist", "VoiceHub/Xcode/VoiceWidget-Info.plist"):
            if omitted_from_public_export(relative):
                continue
            with (REPOSITORY_ROOT / relative).open("rb") as handle:
                plist = plistlib.load(handle)
            self.assertEqual(plist["CFBundleVersion"], plist["CFBundleShortVersionString"])

        if not omitted_from_public_export("VoiceHub/VoiceHub.xcodeproj/project.pbxproj"):
            project = (REPOSITORY_ROOT / "VoiceHub/VoiceHub.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
            self.assertNotIn("CURRENT_PROJECT_VERSION = 26;", project)
            self.assertIn(f"CURRENT_PROJECT_VERSION = {expected_version};", project)

        build_script = (REPOSITORY_ROOT / "VoiceHub" / "build.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn('cp "$plist"', build_script)
        self.assertIn("com.driptothebone.voicehub", build_script)
        self.assertIn("security find-identity", build_script)
        self.assertNotIn("security find-certificate", build_script)
        # Refuse to sign an app that carries the builder's home path or user name.
        self.assertIn('grep -rlaF "${leak_patterns[@]}" "$appdir"', build_script)
        self.assertIn('strip -S "$appdir/Contents/MacOS/$product"', build_script)
        self.assertIn("relocate_python_runtime.py", build_script)
        # Legacy-UI regression guard: the real SDK version must be pinned at link time.
        self.assertIn("-Xlinker -platform_version -Xlinker macos", build_script)
        self.assertIn('[ "$LINKED_SDK" = "$SDK_VERSION" ]', build_script)

        readme = (REPOSITORY_ROOT / "README.md").read_text(encoding="utf-8")
        # The README points at the latest release and never pins a stale DMG
        # name or an obsolete "candidate" status that drifts after each release.
        self.assertIn("releases/latest", readme)
        self.assertNotRegex(readme, r"Voice-Hub-\d+\.\d+\.\d+-\d+-arm64\.dmg")
        self.assertNotIn("local test candidate", readme)
        self.assertIn("Download 3.1 GB", readme)

        api_documentation = (REPOSITORY_ROOT / "docs" / "API.md").read_text(
            encoding="utf-8"
        )
        self.assertIn(f'"version": "{expected_version}"', api_documentation)
        # /health reports the app's CFBundleVersion, which equals the version.
        self.assertIn(f'"build": "{expected_version}"', api_documentation)
        self.assertNotIn('"platform": "linux"', api_documentation)

        audit = (REPOSITORY_ROOT / "scripts" / "audit-public-tree.py").read_text(
            encoding="utf-8"
        )
        self.assertIn(f'version = "{expected_version}"', audit)

    def test_python_helpers_never_write_bytecode_into_the_signed_app(self) -> None:
        for relative in (
            "VoiceHub/kokoro-synth.sh",
            "VoiceHub/voicehub-speak.sh",
            "VoiceHub/build/whisper_wrapper.sh",
        ):
            script = (REPOSITORY_ROOT / relative).read_text(encoding="utf-8")
            self.assertIn(
                "export PYTHONDONTWRITEBYTECODE=1",
                script,
                f"{relative} may invalidate the app signature by creating __pycache__",
            )

    def test_kokoro_helpers_resolve_weights_outside_runtime_directory(self) -> None:
        for relative in (
            "VoiceHub/kokoro-synth.sh",
        ):
            script = (REPOSITORY_ROOT / relative).read_text(encoding="utf-8")
            self.assertIn('KOKORO_ROOT="$MODELS_ROOT/kokoro"', script, relative)
            self.assertIn('KOKORO_DIR="$KOKORO_ROOT/runtime"', script, relative)
            # No model ships in the app: the packaged helper reads the weights
            # from the models folder too, never from VOICEHUB_HOME.
            self.assertNotIn("$VOICEHUB_HOME/models", script, relative)
            self.assertEqual(script.count('KOKORO_ROOT="'), 1, relative)
            self.assertIn('$KOKORO_ROOT/kokoro-v1.0.onnx', script, relative)
            self.assertIn('$KOKORO_ROOT/voices-v1.0.bin', script, relative)
            self.assertIn('Kokoro(sys.argv[6], sys.argv[7]', script, relative)

        playback = (REPOSITORY_ROOT / "VoiceHub/voicehub-speak.sh").read_text()
        self.assertIn('"$ROOT/kokoro-synth.sh" "$TEXTFILE" "$WAVFILE"', playback)

    def test_directly_invoked_release_scripts_are_executable(self) -> None:
        allowlist = (REPOSITORY_ROOT / "scripts/public-source-allowlist.txt").read_text(encoding="utf-8")
        scripts = [
            line for line in allowlist.splitlines()
            if line and not line.startswith("#") and line.endswith(".sh")
        ]
        for relative in scripts:
            mode = stat.filemode((REPOSITORY_ROOT / relative).stat().st_mode)
            self.assertEqual(mode[3], "x", relative)
            top = subprocess.run(
                ["git", "-C", str(REPOSITORY_ROOT), "rev-parse", "--show-toplevel"],
                text=True, capture_output=True,
            )
            if top.returncode == 0 and Path(top.stdout.strip()).resolve() == REPOSITORY_ROOT.resolve():
                staged = subprocess.check_output(
                    ["git", "-C", str(REPOSITORY_ROOT), "ls-files", "--stage", "--", relative],
                    text=True,
                ).split()[0]
                self.assertEqual(staged, "100755", f"Git executable bit missing: {relative}")

    def test_whisper_staging_preserves_complete_manifest_and_wrapper(self) -> None:
        script = (REPOSITORY_ROOT / "VoiceHub/build.sh").read_text(encoding="utf-8")
        block = script[script.index('  local WHISPER_STAGE='):script.index('  cp "$PYTHON_LOCK"')]
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            runtime = base / "runtime"
            (runtime / "bin").mkdir(parents=True)
            (runtime / "lib").mkdir()
            wrapper = (REPOSITORY_ROOT / "VoiceHub/build/whisper_wrapper.sh").read_bytes()
            (runtime / "bin/whisper-cli").write_bytes(wrapper)
            (runtime / "bin/whisper-real").write_bytes(b"fixture native executable")
            (runtime / "lib/libwhisper.dylib").write_bytes(b"fixture library")
            (runtime / "SOURCE-COMMIT").write_text("fixture-commit\n")
            (runtime / "BUILD-CONFIG").write_text("fixture-config\n")
            subprocess.run([sys.executable, str(REPOSITORY_ROOT / "VoiceHub/build/verify_runtime_manifest.py"),
                            "write", str(runtime)], check=True, capture_output=True)
            destination = base / "destination"
            (destination / "bin").mkdir(parents=True)
            (destination / "lib").mkdir()
            env = dict(os.environ, WHISPER_RUNTIME=str(runtime), WHISPER_COMMIT="fixture-commit",
                       RES=str(destination), BINP=str(destination / "bin"), LIBP=str(destination / "lib"))
            result = subprocess.run(["bash", "-c", "set -euo pipefail\nfunction stage() {\n" + block + "\n}\nstage"],
                                    cwd=REPOSITORY_ROOT / "VoiceHub", env=env,
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((destination / "bin/whisper").read_bytes(), wrapper)
            self.assertFalse((destination / "ThirdParty/whisper-runtime-stage").exists())

    def test_all_macho_staging_uses_checked_verification(self) -> None:
        ffmpeg = (REPOSITORY_ROOT / "scripts/build-lgpl-ffmpeg.sh").read_text(encoding="utf-8")
        app_build = (REPOSITORY_ROOT / "VoiceHub/build.sh").read_text(encoding="utf-8")
        whisper_build = (REPOSITORY_ROOT / "scripts/build-whisper-macos.sh").read_text(encoding="utf-8")
        self.assertIn("VoiceHub/build/vendor_dylibs.py", ffmpeg)
        self.assertIn('verify_runtime_manifest.py" write', ffmpeg)
        self.assertIn('verify_runtime_manifest.py" verify', ffmpeg)
        self.assertIn("SOURCE-VERSIONS", ffmpeg)
        self.assertIn("BUILD-CONFIG", ffmpeg)
        self.assertIn("make install >/dev/null", ffmpeg)
        self.assertIn('$PREFIX/ff/bin/ffmpeg', ffmpeg)
        self.assertIn('FFMPEG_LICENSE "LGPL version 2\\.1 or later"', ffmpeg)
        self.assertIn('CONFIG_GPL 0', ffmpeg)
        self.assertIn('CONFIG_NONFREE 0', ffmpeg)
        self.assertIn('CONFIG_VERSION3 0', ffmpeg)
        self.assertNotIn('$RAW/bin/ffmpeg', ffmpeg)
        self.assertNotIn("install_name_tool -change", ffmpeg)
        self.assertIn("verify_runtime_manifest.py", whisper_build)
        self.assertIn("whisper_wrapper.sh", whisper_build)
        self.assertIn('chmod 0755 "$DEST/bin/whisper-cli"', whisper_build)
        self.assertIn("embed_runtime", app_build)
        self.assertIn("VoiceWidget", app_build)
        self.assertIn("--embed", app_build)
        self.assertNotIn("VOICEHUB_MODELS_ROOT", app_build, "the app build reads no models")
        self.assertIn("VOICEHUB_FFMPEG_ROOT", app_build)
        self.assertIn("VOICEHUB_WHISPER_RUNTIME_ROOT", app_build)
        self.assertIn('verify_runtime_manifest.py verify "$FFDIR"', app_build)
        self.assertIn("ThirdParty/ffmpeg", app_build)
        self.assertNotIn("--tts-assets", app_build, "Kokoro is downloaded in-app, not embedded")
        self.assertNotIn("kokoro-v1.0.onnx", app_build)
        self.assertNotIn("voices-v1.0.bin", app_build)
        self.assertNotIn("$RES/models", app_build)
        self.assertIn("verify_runtime_manifest.py materialize", app_build)
        self.assertNotIn("ggml-base.en.bin", app_build)
        self.assertNotIn("ggml-large-v3-turbo.bin", app_build)
        self.assertNotIn("models/piper", app_build)

        mac_lock = (
            REPOSITORY_ROOT / "requirements" / "embed-macos-arm64.lock"
        ).read_text(encoding="utf-8")
        self.assertIn("kokoro-onnx==", mac_lock)
        self.assertIn("piper-tts==1.8.0", mac_lock, "Piper runtime is bundled; voices are downloads")

    def test_downloadable_dmg_requires_and_carries_the_complete_runtime_contract(self) -> None:
        packager = (REPOSITORY_ROOT / "VoiceHub" / "make-dmg.sh").read_text(
            encoding="utf-8"
        )
        allowlist = (
            REPOSITORY_ROOT / "scripts" / "public-source-allowlist.txt"
        ).read_text(encoding="utf-8").splitlines()
        self.assertIn("VoiceHub/make-dmg.sh", allowlist)
        self.assertIn("scripts/tests/test_storage_entrypoints.py", allowlist)
        self.assertIn("requirements/embed-macos-arm64.lock", allowlist)
        self.assertIn("Contents/Resources/VoiceHub_HOME", packager)
        self.assertNotIn('  "$RUNTIME/models/whisper/ggml-large-v3.bin"', packager)
        self.assertNotIn('  "$RUNTIME/models/kokoro/kokoro-v1.0.onnx"', packager)
        self.assertIn('[ ! -e "$RUNTIME/models" ]', packager, "the DMG refuses bundled models")
        self.assertIn("kokoro-*.onnx", packager)
        self.assertIn("ggml-*.bin", packager)
        self.assertIn("PlugIns/VoiceWidget.appex", packager)
        self.assertIn("verify_runtime_manifest.py", packager)
        self.assertIn('cp -cR "$APP"', packager)
        self.assertNotIn("must not ship in the first DMG", packager)
        self.assertIn("VOICEHUB_CORRESPONDING_SOURCE", packager)
        self.assertIn("THIRD-PARTY-NOTICES.md", packager)
        self.assertIn("hdiutil verify", packager)
        self.assertIn("2147483648", packager)
        self.assertIn("Voice-Hub-", packager)
        self.assertIn("-arm64.dmg", packager)

    def test_release_build_takes_no_model_inputs_and_manifest_offers_every_model(self) -> None:
        config = json.loads((REPOSITORY_ROOT / "scripts" / "bounded-build.json").read_text(encoding="utf-8"))
        self.assertNotIn("VOICEHUB_MODELS_ROOT", config["environment"])
        self.assertFalse([i for i in config["inputs"] if "MODELS_ROOT" in i or "kokoro" in i])
        manifest = json.loads((REPOSITORY_ROOT / "scripts" / "model-manifest.json").read_text(encoding="utf-8"))
        installs = {asset["install"] for asset in manifest["assets"]}
        # Every model the app uses is an in-app download, Kokoro included.
        self.assertTrue({"whisper/ggml-large-v3.bin", "kokoro/kokoro-v1.0.onnx",
                         "kokoro/voices-v1.0.bin"} <= installs)

    def test_ffmpeg_loaded_library_parser_preserves_paths_with_spaces(self) -> None:
        ffmpeg = (REPOSITORY_ROOT / "scripts/build-lgpl-ffmpeg.sh").read_text(encoding="utf-8")
        self.assertIn('line.split("]: ", 1)[1]', ffmpeg)
        self.assertNotIn("line.rsplit(maxsplit=1)[-1]", ffmpeg)

    def test_corresponding_source_includes_exact_bundled_libsndfile(self) -> None:
        fetch = (REPOSITORY_ROOT / "scripts/fetch-corresponding-source.sh").read_text(encoding="utf-8")
        notices = (REPOSITORY_ROOT / "THIRD-PARTY-NOTICES.md").read_text(encoding="utf-8")
        offer = (REPOSITORY_ROOT / "docs/CORRESPONDING-SOURCE.md").read_text(encoding="utf-8")
        for text in (fetch, notices, offer):
            self.assertIn("libsndfile 1.2.2", text)
        self.assertIn("libsndfile-1.2.2.tar.xz", fetch)
        self.assertIn("3799ca9924d3125038880367bf1468e53a1b7e3686a934f098b7e1d286cdb80e", fetch)
        # Bundled Piper runtime: its source and the exact eSpeak NG it links.
        self.assertIn("piper_tts-1.8.0.tar.gz", fetch)
        self.assertIn("830588aded347df579c91a32703e0fc2a3685d84f1e3533b14f2de69135d4904", fetch)
        self.assertIn("724808c5a83f9ef95fdd0db886ba7ba537ff224a", fetch)
        for text in (notices, offer):
            self.assertIn("piper-tts", text)

    def test_staged_native_kit_resolves_helpers_and_detects_tampering(self) -> None:
        # Exercise the real staging section without downloading or building engines.
        fetch = (REPOSITORY_ROOT / "scripts/fetch-corresponding-source.sh").read_text()
        staging = fetch[fetch.index('MATERIAL="$OUT/build-material"'):]
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary) / "source kit"
            out.mkdir()
            (out / "fixture.tar.gz").write_bytes(b"test archive")
            (out / "fixture.tar.xz").write_bytes(b"second test archive")
            result = subprocess.run(
                ["bash", "-eu", "-o", "pipefail", "-c", staging],
                env=dict(os.environ, ROOT=str(REPOSITORY_ROOT), OUT=str(out)),
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            kit = out / "build-material"
            for builder in ("build-lgpl-ffmpeg.sh", "build-libsndfile-macos.sh", "build-whisper-macos.sh"):
                script = kit / "scripts" / builder
                self.assertTrue(script.is_file(), builder)
                self.assertEqual(script.parent.parent, kit)
                self.assertTrue((script.parent / "bounded_build.py").is_file())
            for helper in ("vendor_dylibs.py", "verify_runtime_manifest.py", "verify_macos_deployment_target.py", "whisper_wrapper.sh"):
                self.assertTrue((kit / "VoiceHub/build" / helper).is_file(), helper)
            for name in ("LICENSE", "PROVENANCE.md", "build.sh", "native-build.yml", "wheel-build.yml"):
                relative = Path("third-party/espeakng-loader") / name
                self.assertEqual((kit / relative).read_bytes(), (REPOSITORY_ROOT / relative).read_bytes())
            command = ["shasum", "-a", "256", "-c", "../BUILD-MATERIAL-SHA256SUMS"]
            verified = subprocess.run(command, cwd=kit, capture_output=True, text=True)
            self.assertEqual(verified.returncode, 0, verified.stderr)
            packager = (REPOSITORY_ROOT / "VoiceHub/make-dmg.sh").read_text()
            package_material = packager[
                packager.index('cp "$SOURCE_ROOT/LICENSE"'):
                packager.index('rm -f "$DMG"')
            ]
            app = Path(temporary) / "fixture.app"
            (app / "Contents/Resources/VoiceHub_HOME").mkdir(parents=True)
            dmg_name = "Voice-Hub-9.8.7-123-arm64.dmg"
            def package_into(name: str) -> subprocess.CompletedProcess[str]:
                destination = Path(temporary) / name
                destination.mkdir()
                return subprocess.run(
                    ["bash", "-eu", "-o", "pipefail", "-c", package_material],
                    env=dict(os.environ, SOURCE_ROOT=str(REPOSITORY_ROOT),
                             STAGING=str(destination), APP=str(app), DMG=str(destination / dmg_name),
                             VOICEHUB_CORRESPONDING_SOURCE=str(out)),
                    capture_output=True, text=True,
                )
            packaged = package_into("disk image staging")
            self.assertEqual(packaged.returncode, 0, packaged.stderr)
            disk = Path(temporary) / "disk image staging"
            public_guide = (REPOSITORY_ROOT / "docs/INSTALL.md").read_text(encoding="utf-8")
            embedded_guide = (disk / "INSTALL.txt").read_text(encoding="utf-8")
            self.assertIn(f"   dmg='{dmg_name}'\n", embedded_guide)
            self.assertIn('shasum -a 256 -c "$dmg.sha256" &&', embedded_guide)
            self.assertIn('spctl -a -t open --context context:primary-signature -vv "$dmg"', embedded_guide)
            self.assertIn("   dmg=''\n", public_guide)
            self.assertNotRegex(public_guide, r"Voice-Hub-\d[\d.]*-[\d.]+-arm64\.dmg")
            self.assertEqual(embedded_guide, public_guide.replace("   dmg=''\n", f"   dmg='{dmg_name}'\n"))
            for relative in ("docs/CORRESPONDING-SOURCE.md", "licenses/GPL-3.0.txt", "licenses/LGPL-2.1.txt"):
                self.assertEqual((disk / relative).read_bytes(), (REPOSITORY_ROOT / relative).read_bytes())
            for license_file in (REPOSITORY_ROOT / "licenses").iterdir():
                self.assertEqual((disk / "licenses" / license_file.name).read_bytes(), license_file.read_bytes())
            self.assertTrue((disk / "licenses/Kokoro-ATTRIBUTION.md").is_file())
            with (kit / "VoiceHub/build/whisper_wrapper.sh").open("a") as stream:
                stream.write("\n# altered after staging\n")
            altered = subprocess.run(command, cwd=kit, capture_output=True, text=True)
            self.assertNotEqual(altered.returncode, 0)
            self.assertIn("whisper_wrapper.sh: FAILED", altered.stdout)
            refused = package_into("tampered staging")
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("whisper_wrapper.sh: FAILED", refused.stdout)
            self.assertFalse((Path(temporary) / "tampered staging/corresponding-source").exists())


class PublicSnapshotExportTests(unittest.TestCase):
    def test_allowlist_covers_every_swift_source_and_test(self) -> None:
        allowlist = {
            line.strip() for line in (
                REPOSITORY_ROOT / "scripts" / "public-source-allowlist.txt"
            ).read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }
        swift_files = {
            path.relative_to(REPOSITORY_ROOT).as_posix()
            for folder in ("Sources", "Tests")
            for path in (REPOSITORY_ROOT / "VoiceHub" / folder).rglob("*.swift")
        }
        self.assertEqual(swift_files - allowlist, set())

    LINUX_SETUP_PATHS = (
        ".github/workflows/linux.yml",
        "linux/.gitignore",
        "linux/README.md",
        "linux/build-whisper.sh",
        "linux/install-tts-runtime.sh",
        "linux/install.sh",
        "linux/systemd/voice-hub-server.service.in",
        "linux/tts-requirements.in",
        "requirements/linux.lock",
    )

    def test_public_export_includes_linux_server_setup(self) -> None:
        # Owner decision (2026-11-28): the public source ships the experimental
        # Linux headless server and its setup, so a Mac can use a Linux speech
        # server built from public source. The download stays macOS only.
        allowlist = {
            line.strip() for line in (
                REPOSITORY_ROOT / "scripts" / "public-source-allowlist.txt"
            ).read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }
        for relative in self.LINUX_SETUP_PATHS:
            self.assertIn(relative, allowlist)
            self.assertTrue((REPOSITORY_ROOT / relative).is_file(), relative)
        for relative in ("README.md", "docs/INSTALL.md", "CONTRIBUTING.md"):
            text = (REPOSITORY_ROOT / relative).read_text(encoding="utf-8")
            self.assertIn("linux/README.md", text, relative)
            self.assertNotIn("planned but not available", text, relative)

    def test_linux_readme_discloses_experimental_status(self) -> None:
        relative = "linux/README.md"
        text = (REPOSITORY_ROOT / relative).read_text(encoding="utf-8")
        self.assertIn("**Status: experimental.**", text)
        self.assertIn("there is no\n> packaged Linux release yet", text)
        self.assertNotIn("Private development source", text)
        # Say exactly where it was run, and what has not been run yet.
        self.assertIn("one x86_64 Debian 13 machine", text)
        self.assertIn("On ARM64 (an NVIDIA GB10 machine", text)
        self.assertIn("Not tried yet: a reboot with the", text)

    def test_readme_shows_both_themes_and_standard_switch(self) -> None:
        text = (REPOSITORY_ROOT / "README.md").read_text(encoding="utf-8")
        self.assertIn("fun default", text)
        self.assertIn("Settings → Appearance → Theme → Standard", text)
        for theme in ("retro", "standard"):
            relative = f"docs/images/voice-hub-{theme}-popover.png"
            self.assertIn(relative, text)
            self.assertTrue((REPOSITORY_ROOT / relative).is_file())

    def test_api_docs_disclose_bounded_long_transcription(self) -> None:
        text = (REPOSITORY_ROOT / "docs/API.md").read_text(encoding="utf-8")
        self.assertNotIn("does not impose a model-job timeout", text)
        self.assertIn("10-minute transcription deadline", text)
        self.assertIn("Keep the original audio", text)
        self.assertIn("not a guaranteed 30-minute", text)

    def test_root_pyproject_is_the_macos_package(self) -> None:
        # The root pyproject.toml ships in the public export, so it must not
        # describe the Linux service (its name, readme, packages or command).
        # Runs in the private tree and inside the export alike.
        pyproject = (REPOSITORY_ROOT / "pyproject.toml").read_text(encoding="utf-8")
        self.assertNotRegex(pyproject, r"(?i)linux")
        self.assertRegex(pyproject, r'(?m)^name\s*=\s*"voicehub"$')
        self.assertRegex(pyproject, r'(?m)^readme\s*=\s*"README.md"$')
        self.assertRegex(pyproject, r"(?m)^packages\s*=\s*\[\]$")
        self.assertNotIn("[project.scripts]", pyproject)
        self.assertNotIn("data-files", pyproject)
        extras = re.findall(
            r"(?m)^([A-Za-z0-9_-]+)\s*=\s*\[",
            pyproject.split("[project.optional-dependencies]", 1)[1].split("\n[", 1)[0],
        )
        self.assertEqual(extras, ["macos-embedded"])
        mac_lock = (
            REPOSITORY_ROOT / "requirements" / "embed-macos-arm64.lock"
        ).read_text(encoding="utf-8")
        self.assertNotRegex(mac_lock, r"(?i)linux")
        self.assertIn("uv pip compile pyproject.toml --extra macos-embedded", mac_lock)
        self.assertIn("# via voicehub (pyproject.toml)", mac_lock)

    def test_linux_install_builds_the_swift_server(self) -> None:
        # Linux runs the Swift voice-hub-server; the old Python service
        # (linux/voicehub_linux, linux/pyproject.toml) is gone.
        install_path = "linux/install.sh"
        self.assertFalse((REPOSITORY_ROOT / "linux" / "voicehub_linux").exists())
        self.assertFalse((REPOSITORY_ROOT / "linux" / "pyproject.toml").exists())
        install = (REPOSITORY_ROOT / install_path).read_text(encoding="utf-8")
        self.assertIn("--product voice-hub-server", install)
        self.assertIn('"$REPO_ROOT/VoiceHub/kokoro-voices.json"', install)
        self.assertIn('"$SCRIPT_DIR/build-whisper.sh"', install)
        # GPU Whisper is asked for (--cuda), never picked or dropped silently.
        self.assertIn("--cuda) WITH_CUDA=1", install)
        self.assertIn('VOICEHUB_WHISPER_CUDA="$WITH_CUDA"', install)
        whisper = (REPOSITORY_ROOT / "linux" / "build-whisper.sh").read_text(encoding="utf-8")
        self.assertIn('CUDA="${VOICEHUB_WHISPER_CUDA:-0}"', whisper)
        self.assertIn('-DGGML_CUDA="$GGML_CUDA"', whisper)
        self.assertIn('"GGML_CUDA=$GGML_CUDA"', whisper)
        self.assertIn('"$SCRIPT_DIR/install-tts-runtime.sh"', install)
        self.assertTrue((REPOSITORY_ROOT / "VoiceHub" / "kokoro-voices.json").is_file())
        unit = (REPOSITORY_ROOT / "linux" / "systemd" / "voice-hub-server.service.in").read_text(
            encoding="utf-8")
        self.assertIn("ExecStart=@BINDIR@/voice-hub-server", unit)
        self.assertIn("Restart=on-failure", unit)
        self.assertNotRegex(unit, r"(?m)^Environment=.*VOICEHUB_SERVER_BIND",
                            "the unit never opens the network by itself")
        runtime = (REPOSITORY_ROOT / "linux" / "install-tts-runtime.sh").read_text(encoding="utf-8")
        self.assertIn("--require-hashes", runtime)
        linux_lock = (REPOSITORY_ROOT / "requirements" / "linux.lock").read_text(
            encoding="utf-8")
        self.assertIn("uv pip compile linux/tts-requirements.in -c requirements/embed-macos-arm64.lock",
                      linux_lock)
        self.assertIn("#   -r linux/tts-requirements.in", linux_lock)

    def make_repository(self, base: Path) -> Path:
        root = base / "source"
        (root / "scripts").mkdir(parents=True)
        for name in ("audit-public-tree.py", "export-public-snapshot.sh"):
            shutil.copy2(REPOSITORY_ROOT / "scripts" / name, root / "scripts" / name)
        (root / "pyproject.toml").write_text(
            '[project]\nversion = "1.6.65"\nlicense = "MIT"\n', encoding="utf-8"
        )
        (root / "README.md").write_text("public snapshot\n", encoding="utf-8")
        (root / "VoiceHub").mkdir()
        (root / "VoiceHub/Package.swift").write_text("// fixture package\n")
        (root / "scripts" / "public-source-allowlist.txt").write_text(
            "README.md\nVoiceHub/Package.swift\npyproject.toml\nscripts/audit-public-tree.py\nscripts/export-public-snapshot.sh\nscripts/public-source-allowlist.txt\n",
            encoding="utf-8",
        )
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.name", "Fixture"], check=True)
        subprocess.run(
            ["git", "-C", str(root), "config", "user.email", "fixture@example.invalid"],
            check=True,
        )
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "fixture"], check=True)
        return root

    def run_tree_audit(self, root: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(root / "scripts/audit-public-tree.py"), str(root)],
            check=False, capture_output=True, text=True,
        )

    def test_private_checkout_is_refused_with_a_pointer_to_the_export(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            (root / ".gitattributes").write_text(
                "CLAUDE.md export-ignore\n.gitattributes export-ignore\n", encoding="utf-8")
            (root / "CLAUDE.md").write_text("private working notes\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "private files"], check=True)

            refused = self.run_tree_audit(root)
            self.assertEqual(refused.returncode, 2, refused.stdout)
            self.assertIn("audits an exported public snapshot, not the private checkout", refused.stdout)
            self.assertIn(".gitattributes, CLAUDE.md", refused.stdout)
            self.assertIn("scripts/export-public-snapshot.sh", refused.stdout)
            self.assertNotIn("Public snapshot audit", refused.stdout)

            # The export of that same checkout strips the private files and passes.
            destination = Path(temporary) / "export"
            result = self.run_export(root, destination)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertFalse((destination / "CLAUDE.md").exists())
            exported = self.run_tree_audit(destination)
            self.assertEqual(exported.returncode, 0, exported.stdout)
            self.assertIn("Public snapshot audit passed", exported.stdout)

            # A tree carrying the export manifest is always audited in full, so
            # export-ignored files that leak into it still fail.
            shutil.copy2(destination / "SOURCE-MANIFEST.sha256", root / "SOURCE-MANIFEST.sha256")
            leaked = self.run_tree_audit(root)
            self.assertEqual(leaked.returncode, 1, leaked.stdout)
            self.assertIn("private artifact is tracked: CLAUDE.md", leaked.stdout)

    def test_public_repository_checkout_is_still_audited(self) -> None:
        # A Git checkout without export-ignored files (the public repository)
        # gets the full audit: it passes clean and still fails on a leak.
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            self.assertEqual(AUDIT.private_checkout_markers(root), [])
            clean = self.run_tree_audit(root)
            self.assertEqual(clean.returncode, 0, clean.stdout)
            self.assertIn("Public snapshot audit passed", clean.stdout)

            (root / "CLAUDE.md").write_text("private working notes\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "CLAUDE.md"], check=True)
            leaked = self.run_tree_audit(root)
            self.assertEqual(leaked.returncode, 1, leaked.stdout)
            self.assertIn("private artifact is tracked: CLAUDE.md", leaked.stdout)

    def test_this_private_checkout_gets_the_export_only_message(self) -> None:
        if not AUDIT.private_checkout_markers(REPOSITORY_ROOT):
            self.skipTest("not the private source checkout")
        result = subprocess.run(
            [sys.executable, str(AUDIT_PATH)], check=False, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("not the private checkout", result.stdout)
        self.assertIn("scripts/export-public-snapshot.sh", result.stdout)

    def run_export(self, root: Path, destination: Path) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as private:
            stub = Path(private) / "swift"
            stub.write_text('#!/bin/sh\nexit "${FIXTURE_SWIFT_STATUS:-0}"\n')
            stub.chmod(0o755)
            (root / "VoiceHub").mkdir(exist_ok=True)
            # Empty untracked directories do not dirty the fixture repository.
            policy = Path(private) / "denylist.txt"
            policy.write_text("Syntheticonlyterm\n", encoding="utf-8")
            return subprocess.run(
                ["bash", str(root / "scripts/export-public-snapshot.sh"), str(destination)],
                check=False, capture_output=True, text=True,
                env={**os.environ, "PATH": private + os.pathsep + os.environ["PATH"], "TIC_PRIVACY_DENYLIST": str(policy)},
            )

    def test_export_fails_when_swift_validation_fails(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            with patch.dict(os.environ, {"FIXTURE_SWIFT_STATUS": "42"}):
                result = self.run_export(root, Path(temporary) / "export")
            self.assertEqual(result.returncode, 42)
            self.assertNotIn("Public source snapshot exported", result.stdout)

    def test_export_rejects_destinations_inside_source_or_git_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            for destination in (root / "absent", root / "empty", root / ".git" / "export"):
                if destination.name == "empty":
                    destination.mkdir()
                result = self.run_export(root, destination)
                self.assertNotEqual(result.returncode, 0, destination)
                self.assertIn("inside a Git repository or worktree", result.stderr)

    def test_export_rejects_symlink_into_source_and_other_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = self.make_repository(base)
            nested = root / "nested"
            nested.mkdir()
            link = base / "linked-destination"
            link.symlink_to(nested, target_is_directory=True)
            result = self.run_export(root, link)
            self.assertNotEqual(result.returncode, 0)

            worktree = base / "other-worktree"
            subprocess.run(
                ["git", "-C", str(root), "worktree", "add", "--detach", "-q", str(worktree)],
                check=True,
            )
            result = self.run_export(root, worktree / "export")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("inside a Git repository or worktree", result.stderr)

    def test_export_to_external_empty_directory_is_history_free(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = self.make_repository(base)
            destination = base / "export"
            destination.mkdir()
            result = self.run_export(root, destination)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertFalse((destination / ".git").exists())
            self.assertFalse((destination / "SOURCE-COMMIT").exists())
            self.assertTrue((destination / "SOURCE-MANIFEST.sha256").is_file())
            exported = sorted(p.relative_to(destination).as_posix() for p in destination.rglob("*") if p.is_file())
            self.assertEqual(exported, ["README.md", "SOURCE-MANIFEST.sha256", "VoiceHub/Package.swift", "pyproject.toml", "scripts/audit-public-tree.py", "scripts/export-public-snapshot.sh", "scripts/public-source-allowlist.txt"])

    def test_export_excludes_extra_tracked_path_not_in_allowlist(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            (root / "private.txt").write_text("must not ship\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "extra"], check=True)
            destination = Path(temporary) / "export"
            result = self.run_export(root, destination)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertFalse((destination / "private.txt").exists())

    def test_export_rejects_dirty_tree_and_missing_allowlist_member(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            (root / "README.md").write_text("dirty\n", encoding="utf-8")
            dirty = self.run_export(root, Path(temporary) / "dirty-export")
            self.assertNotEqual(dirty.returncode, 0)
            self.assertIn("dirty tree", dirty.stderr)
            subprocess.run(["git", "-C", str(root), "restore", "README.md"], check=True)
            allowlist = root / "scripts/public-source-allowlist.txt"
            allowlist.write_text(allowlist.read_text(encoding="utf-8") + "missing.txt\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "missing"], check=True)
            missing = self.run_export(root, Path(temporary) / "missing-export")
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("missing from frozen commit", missing.stderr)

    def test_export_rejects_unsafe_allowlisted_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            os.symlink("../private", root / "unsafe-link")
            allowlist = root / "scripts/public-source-allowlist.txt"
            allowlist.write_text(allowlist.read_text(encoding="utf-8") + "unsafe-link\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "symlink"], check=True)
            result = self.run_export(root, Path(temporary) / "export")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unsafe symlink", result.stderr)

    def test_export_preserves_executable_modes_and_omits_private_commit_sha(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            commit = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
            destination = Path(temporary) / "export"
            result = self.run_export(root, destination)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertTrue(os.access(destination / "scripts/export-public-snapshot.sh", os.X_OK))
            for path in destination.rglob("*"):
                if path.is_file():
                    self.assertNotIn(commit.encode(), path.read_bytes(), path)

    def test_manifest_and_allowlist_reject_tampering_or_extra_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = self.make_repository(Path(temporary))
            destination = Path(temporary) / "export"
            result = self.run_export(root, destination)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            (destination / "README.md").write_text("tampered\n", encoding="utf-8")
            audit = subprocess.run(
                [sys.executable, str(destination / "scripts/audit-public-tree.py"), str(destination)],
                text=True, capture_output=True,
            )
            self.assertNotEqual(audit.returncode, 0)
            self.assertIn("digest mismatch", audit.stdout)

            (destination / "README.md").write_text("public snapshot\n", encoding="utf-8")
            (destination / "extra.txt").write_text("unexpected\n", encoding="utf-8")
            audit = subprocess.run(
                [sys.executable, str(destination / "scripts/audit-public-tree.py"), str(destination)],
                text=True, capture_output=True,
            )
            self.assertNotEqual(audit.returncode, 0)
            self.assertIn("differs from allowlist", audit.stdout)


CONTRACT_TEST_PATH = REPOSITORY_ROOT / "scripts" / "contract-test.py"


class ContractTestScriptTests(unittest.TestCase):
    """scripts/contract-test.py follows the same-Mac key rule: on loopback with
    "Require a key from this Mac too" off, a presented key never refuses a
    request; everywhere a key is required an unknown key gets 401."""

    @classmethod
    def setUpClass(cls) -> None:
        spec = importlib.util.spec_from_file_location("contract_test_script", CONTRACT_TEST_PATH)
        assert spec and spec.loader
        cls.script = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.script)

    def test_keys_are_required_off_this_mac_or_with_require_key(self) -> None:
        required = self.script.key_is_required
        for host in ("127.0.0.1", "127.0.0.2", "localhost", "::1", "[::1]"):
            self.assertFalse(required(host, False), host)
            self.assertTrue(required(host, True), host)
        for host in ("100.64.0.10", "192.0.2.10"):
            self.assertTrue(required(host, False), host)

    def test_unknown_key_expectation_follows_the_same_mac_rule(self) -> None:
        holds = self.script.unknown_key_clause_holds
        voices = b'{"voices":[]}'
        invalid = b'{"error":"unauthorized","reason":"invalid_key"}'
        missing = b'{"error":"unauthorized","reason":"missing_key"}'
        openai_invalid = b'{"error":{"code":"invalid_key","message":"unauthorized","type":"invalid_request_error"}}'
        # This Mac, option off: the key only names the caller.
        self.assertTrue(holds(False, 200, voices))
        self.assertFalse(holds(False, 401, invalid))
        # A key is required: the never-issued key is refused as invalid.
        self.assertTrue(holds(True, 401, invalid))
        self.assertTrue(holds(True, 401, openai_invalid))
        self.assertFalse(holds(True, 200, voices))
        self.assertFalse(holds(True, 401, missing))

    SERVER_ID = "6f1c2b3a-5d4e-4f60-8a7b-9c0d1e2f3a4b"

    def server_info(self, key) -> dict:
        return {"id": self.SERVER_ID, "name": "speech-box", "platform": "linux", "version": "1.6.65", "port": 8788,
                "addresses": [{"network": "lan", "address": "192.0.2.10", "open": True},
                              {"network": "tailscale", "address": "100.64.0.5", "open": False,
                               "reason": "switch_off", "dns_name": "speech-box.example.ts.net"}],
                "models": {"stt": [], "tts": {"kokoro": 0, "piper": 0}}, "key": key}

    def test_server_info_problems_catch_each_contract_break(self) -> None:
        problems = self.script.server_info_problems
        health = {"id": self.SERVER_ID, "platform": "linux"}
        key = {"name": "macbook", "scopes": ["stt"], "expires_at": None}
        self.assertEqual(problems(self.server_info(key), health, True, "vhk_secret"), [])
        self.assertEqual(problems(self.server_info(None), health, False), [])
        self.assertTrue(self.script.is_uuid(self.SERVER_ID))
        for bad in ("", "6f1c", None, 7, self.SERVER_ID.upper()):
            self.assertFalse(self.script.is_uuid(bad), bad)
        cases = {
            "id differs": dict(self.server_info(key), id="00000000-0000-4000-8000-000000000000"),
            "fields": {k: v for k, v in self.server_info(key).items() if k != "models"},
            "reason": dict(self.server_info(key), addresses=[{"network": "lan", "address": "192.0.2.10", "open": False}]),
            "reason must": dict(self.server_info(key), addresses=[
                {"network": "lan", "address": "192.0.2.10", "open": True, "reason": "open"}]),
            "dns_name": dict(self.server_info(key), addresses=[
                {"network": "lan", "address": "192.0.2.10", "open": True, "dns_name": "x.ts.net"}]),
            "models must": dict(self.server_info(key), models={"stt": []}),
            "key must": self.server_info(None),
            "secret": dict(self.server_info(key), name="vhk_secret"),
        }
        for label, info in cases.items():
            self.assertTrue(problems(info, health, True, "vhk_secret"), label)
        self.assertTrue(problems(self.server_info(key), health, False), "a keyless caller gets key: null")

    def run_against_stub(self, require_key: bool, extra: list[str],
                         identity: bool = False) -> subprocess.CompletedProcess[str]:
        """Runs the script against a loopback stub that answers like Voice Hub
        (an older server unless `identity`: then `/health` has an id and
        `/server/info` answers)."""
        import http.server
        import json
        import threading

        valid_key = "vhk_0000abcd_" + "B" * 43
        server_info = self.server_info
        server_id = self.SERVER_ID

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def answer(self, status: int, payload: dict) -> None:
                body = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if self.path == "/health":
                    health = {"status": "ok", "version": "1", "build": "1",
                              "whisper": False, "kokoro": False, "piper": False}
                    if identity:
                        health.update(id=server_id, platform="linux")
                    self.answer(200, health)
                    return
                if self.path not in ("/voices", "/server/info") or (self.path == "/server/info" and not identity):
                    self.answer(404, {"error": "not found"})
                    return
                ok = {"voices": []} if self.path == "/voices" else None
                header = self.headers.get("Authorization", "")
                token = header[len("Bearer "):] if header.startswith("Bearer ") else ""
                if not require_key:
                    # A key never refuses on this Mac (and is not the caller).
                    self.answer(200, ok or server_info(None))
                elif not token:
                    self.answer(401, {"error": "unauthorized", "reason": "missing_key"})
                elif token != valid_key:
                    self.answer(401, {"error": "unauthorized", "reason": "invalid_key"})
                else:
                    self.answer(200, ok or server_info({"name": "contract", "scopes": ["stt", "tts"],
                                                        "expires_at": None}))

            def do_POST(self) -> None:
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                self.answer(404, {"error": "not found"})

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        command = [sys.executable, str(CONTRACT_TEST_PATH), "--host", "127.0.0.1",
                   "--port", str(server.server_address[1]), "--quick"] + extra
        if require_key:
            command.append("--require-key")
        environment = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run(command, capture_output=True, text=True, timeout=60, env=environment)
        result.stdout = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
        return result

    def test_documented_same_mac_run_expects_an_unknown_key_to_get_200(self) -> None:
        result = self.run_against_stub(require_key=False, extra=[])
        self.assertIn("PASS this Mac without a key → 200", result.stdout)
        self.assertIn("PASS this Mac, unknown key → 200", result.stdout)
        self.assertNotIn("FAIL unknown key", result.stdout)

    def test_require_key_run_expects_an_unknown_key_to_get_401(self) -> None:
        result = self.run_against_stub(require_key=True, extra=[])
        self.assertIn("PASS protected endpoint without a key → 401 missing_key", result.stdout)
        self.assertIn("PASS unknown key → 401 invalid_key", result.stdout)
        # An older server (no id) is not a failure: identity checks are skipped.
        self.assertIn("older server: /health has no id; /server/info checks skipped", result.stdout)
        # Without --api-key the script stops after the key clauses, all passed.
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_server_identity_clauses(self) -> None:
        # Issue #80: a server with an id answers /server/info only with a key.
        result = self.run_against_stub(require_key=True, extra=[], identity=True)
        for line in ("PASS /health id is a server ID (UUID)", "PASS /health platform is linux or macos",
                     "PASS /health lists no addresses", "PASS /server/info without a key → 401 missing_key"):
            self.assertIn(line, result.stdout)
        self.assertEqual(result.returncode, 0, result.stdout)
        keyed = self.run_against_stub(require_key=True, extra=["--api-key", "vhk_0000abcd_" + "B" * 43],
                                      identity=True)
        self.assertIn("PASS /server/info with the key → 200", keyed.stdout)
        self.assertIn("PASS /server/info shape:", keyed.stdout)
        self.assertNotIn("FAIL /server/info", keyed.stdout)
        local = self.run_against_stub(require_key=False, extra=[], identity=True)
        self.assertIn("PASS this Mac without a key → /server/info 200", local.stdout)
        self.assertIn("PASS /server/info shape:", local.stdout)

    def test_a_key_passed_on_this_mac_is_not_reported_as_checked(self) -> None:
        # On this Mac without --require-key any key gets 200, so the clause must
        # not read as proof that the key works.
        self.assertEqual(self.script.key_clause_label(True), "protected endpoint with the key → 200")
        self.assertIn("does not check keys", self.script.key_clause_label(False))
        result = self.run_against_stub(require_key=False, extra=["--api-key", "vhk_ffffffff_" + "C" * 43])
        self.assertIn("PASS protected endpoint with the key → 200 (this Mac does not check keys", result.stdout)


class DocumentationDecisionTests(unittest.TestCase):
    """The public docs keep stating the integrator decisions, and their
    relative links and anchors resolve."""

    def read(self, relative: str) -> str:
        return (REPOSITORY_ROOT / relative).read_text(encoding="utf-8")

    def test_same_mac_keys_never_refuse_in_the_auth_docs(self) -> None:
        api = self.read("docs/API.md")
        self.assertNotIn("A presented key is always checked, from any address, including this Mac", api)
        self.assertIn("a key never refuses a request and never changes what it may do", api)
        architecture = self.read("docs/ARCHITECTURE.md")
        self.assertNotIn("is always checked: unknown, revoked or expired", architecture)

    def test_cli_reference_matches_the_cli_output(self) -> None:
        cli = self.read("docs/CLI.md")
        self.assertNotIn('"quitting": true', cli)
        self.assertIn('{"ok": true, "running": false, "was_running": true}', cli)
        self.assertNotIn('{"event": "state"', cli)
        # Piper is back as an optional download (issue #27): its switch is documented.
        self.assertIn("`engines.piper`", cli)
        self.assertIn("23:59:59 in this Mac's time zone", cli)
        self.assertIn("`--play`", cli)
        self.assertIn("Exit code: 7 when at least one issue has severity `action`", cli)

    def test_doctor_exit_zero_is_not_described_as_nothing_left(self) -> None:
        self.assertNotIn("exit 0 = nothing left to fix", self.read("docs/AGENT-SETUP.md"))
        self.assertNotIn("exits 7 while one is missing", self.read("docs/QA.md"))

    def flat(self, relative: str) -> str:
        """The document with every run of whitespace (line wraps) as one space."""
        return re.sub(r"\s+", " ", self.read(relative))

    def test_doctor_severities_in_the_docs_match_the_app(self) -> None:
        source = "VoiceHub/Sources/VoiceCore/DoctorIssues.swift"
        if omitted_from_public_export(source):
            self.skipTest("app source not in this tree")
        severities: dict[str, set[str]] = {}
        for issue_id, severity in re.findall(r'DoctorIssue\(id: "(\w+)", severity: \.(\w+)', self.read(source)):
            severities.setdefault(issue_id, set()).add(severity)
        # D2: only a denied or restricted microphone needs a person.
        self.assertEqual({i for i, s in severities.items() if "action" in s}, {"microphone"})
        self.assertEqual(severities.get("accessibility"), {"info"})
        self.assertIn("warning", severities.get("automation", set()))
        permissions = self.flat("docs/PERMISSIONS.md")
        self.assertIn("a refused Automation approval is a `warning`", permissions)
        self.assertNotIn("optional approvals and prompts macOS has not shown yet are listed as `info`", permissions)
        cli = self.flat("docs/CLI.md")
        self.assertIn("Automation denied", cli)
        self.assertIn("Accessibility is not granted", cli)

    def test_job_visibility_and_rechecks_are_stated_precisely(self) -> None:
        architecture = self.flat("docs/ARCHITECTURE.md")
        # The control channel polls ownerless jobs too (voice-hub transcribe).
        self.assertNotIn("only keyless local callers can poll them", architecture)
        self.assertIn("and the control channel", architecture)
        # Remote access is re-checked per connection and again per request.
        self.assertIn("again for every request", architecture)
        api = self.flat("docs/API.md")
        self.assertIn("still logged with `status` 403", api)
        cli = self.flat("docs/CLI.md")
        # base/small/medium are pinned downloads now (issue #27); only a name
        # outside the manifest is one Voice Hub cannot download.
        self.assertNotIn("does not know at all", cli)
        self.assertNotIn("which Voice Hub cannot download) exits 5", cli.replace("`--model tiny`, which Voice Hub cannot download) exits 5", ""))
        self.assertIn("`--model tiny`, which Voice Hub cannot download", cli)

    def test_relative_links_and_anchors_resolve(self) -> None:
        def slug(heading: str) -> str:
            heading = re.sub(r"[`*_]", "", heading.strip().lower())
            return re.sub(r"[^\w\- ]", "", heading).replace(" ", "-")

        def anchors(path: Path) -> set[str]:
            return {slug(match.group(1)) for match in
                    re.finditer(r"(?m)^#{1,6}\s+(.*)$", path.read_text(encoding="utf-8"))}

        documents = [REPOSITORY_ROOT / "README.md"] + sorted((REPOSITORY_ROOT / "docs").glob("*.md"))
        problems = []
        for document in documents:
            text = re.sub(r"```.*?```", "", document.read_text(encoding="utf-8"), flags=re.S)
            for match in re.finditer(r"\]\(([^)\s]+)\)|href=\"([^\"]+)\"", text):
                target = match.group(1) or match.group(2)
                if re.match(r"^[a-z]+:", target):
                    continue
                path, _, fragment = target.partition("#")
                destination = (document.parent / path).resolve() if path else document
                name = document.relative_to(REPOSITORY_ROOT).as_posix()
                if not destination.exists():
                    relative = destination.relative_to(REPOSITORY_ROOT).as_posix()
                    if not omitted_from_public_export(relative):
                        problems.append(f"{name}: missing {target}")
                    continue
                if fragment and destination.suffix == ".md" and slug(fragment) not in anchors(destination):
                    problems.append(f"{name}: no heading for {target}")
        self.assertEqual(problems, [])


if __name__ == "__main__":
    unittest.main()
