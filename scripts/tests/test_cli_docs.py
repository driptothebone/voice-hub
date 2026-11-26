"""docs/CLI.md must describe every voice-hub command and every setting.

The command list comes from the CLI's own help table (CLIHelp.swift) and the
setting keys from the settings registry (SettingsRegistry.swift), so a new
command or setting cannot ship undocumented.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
CLI_HELP = REPOSITORY_ROOT / "VoiceHub/Sources/VoiceHubCLI/CLIHelp.swift"
REGISTRY = REPOSITORY_ROOT / "VoiceHub/Sources/VoiceCore/SettingsRegistry.swift"
CLI_DOC = REPOSITORY_ROOT / "docs/CLI.md"


def command_paths(source: str) -> list[list[str]]:
    paths = []
    for match in re.finditer(r"CLICommandSpec\(\[([^\]]*)\]", source):
        words = re.findall(r'"([^"]+)"', match.group(1))
        if words:
            paths.append(words)
    return paths


def setting_keys(source: str) -> set[str]:
    keys = set(re.findall(r'"((?:tts|stt|dictation|audio|interface|engines|network|speech)\.[a-z0-9_]+)"', source))
    for name in re.findall(r'\(\.[A-Za-z]+, "([a-z_]+)"\)', source):
        keys.add(f"shortcuts.{name}")
    return keys


class CLIDocumentationTests(unittest.TestCase):
    def setUp(self) -> None:
        for path in (CLI_HELP, REGISTRY, CLI_DOC):
            if not path.is_file():
                self.skipTest(f"{path.relative_to(REPOSITORY_ROOT)} is not in this tree")
        self.doc = CLI_DOC.read_text(encoding="utf-8")

    def test_every_command_is_documented(self) -> None:
        paths = command_paths(CLI_HELP.read_text(encoding="utf-8"))
        self.assertGreater(len(paths), 40, "the help table was not found")
        missing = [" ".join(path) for path in paths
                   if f"voice-hub {' '.join(path)}" not in self.doc]
        self.assertEqual(missing, [], "commands without a docs/CLI.md entry")

    def test_every_setting_is_in_the_settings_table(self) -> None:
        keys = setting_keys(REGISTRY.read_text(encoding="utf-8"))
        self.assertGreater(len(keys), 20, "the settings registry was not found")
        table = self.doc.split("## Settings keys", 1)[-1]
        missing = sorted(key for key in keys if f"`{key}" not in table)
        self.assertEqual(missing, [], "settings without a row in the docs/CLI.md settings table")


if __name__ == "__main__":
    unittest.main()
