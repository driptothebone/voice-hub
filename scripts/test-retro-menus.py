#!/usr/bin/env python3
"""Run isolated real-AppKit dropdown regressions; never start the app/services."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--evidence", type=Path)
args = parser.parse_args()
kit = root / "Sources/TicToolsTheme"
if not kit.exists():
    kit = root / "VoiceHub/Sources/TicToolsTheme"
brand = "voice-hub" if (root / "VoiceHub").exists() else "services-hub" if (root / "Sources/ServicesHub").exists() else "snippet-bar"
with tempfile.TemporaryDirectory(prefix="tic-tools-retro-menu-") as tmp:
    scratch = Path(tmp)
    sources = sorted(kit.glob("*.swift"))
    # SwiftPM normally generates this accessor; the isolated compile uses the
    # same checked-in resources, not the installed app or a global preference.
    if (kit / "ThemeLocalization.swift").exists():
        accessor = scratch / "resource_bundle_accessor.swift"
        accessor.write_text("import Foundation\nextension Bundle { static var module: Bundle { Bundle(path: " + json.dumps(str(kit / "Resources")) + ") ?? .main } }\n")
        sources.append(accessor)
    binary = scratch / "menu-regression"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", *map(str, sources),
                    str(root / "Tests/RetroMenuHarness/main.swift"), "-o", str(binary)], check=True)
    env = os.environ.copy()
    if args.evidence:
        env["TIC_TOOLS_MENU_EVIDENCE"] = str(args.evidence.resolve())
    subprocess.run([str(binary), brand], env=env, check=True, timeout=40)
