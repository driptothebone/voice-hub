"""Every button and switch in the app has a command (#101).

docs/CLI.md has an "App ↔ CLI parity" table. This test reads every
Button, Toggle and picker title in the app's SwiftUI sources and checks that
the table names it in bold, and that every `voice-hub …` command the table
gives exists in the CLI's help table (CLIHelp.swift). So a new button cannot
ship without a command, or without saying why it has none.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
SOURCES = REPOSITORY_ROOT / "VoiceHub/Sources"
CLI_HELP = SOURCES / "VoiceHubCLI/CLIHelp.swift"
CLI_DOC = REPOSITORY_ROOT / "docs/CLI.md"
CONTROL = re.compile(
    r'\b(?:Button|Toggle|SettingsToggleRow|ThemedMenuPicker|ThemedSegmentedPicker|Picker)\((?:L\()?"([^"\\]+)"')


def ui_titles() -> dict[str, list[str]]:
    titles: dict[str, list[str]] = {}
    for path in sorted(SOURCES.rglob("*.swift")):
        if "VoiceHubCLI" in path.parts or "VoiceHubControl" in path.parts:
            continue
        for title in CONTROL.findall(path.read_text(encoding="utf-8")):
            titles.setdefault(title, []).append(path.name)
    return titles


def command_paths(source: str) -> set[str]:
    paths = set()
    for match in re.finditer(r"CLICommandSpec\(\[([^\]]*)\]", source):
        words = re.findall(r'"([^"]+)"', match.group(1))
        if words:
            paths.add(" ".join(words))
    return paths


def parity_section(doc: str) -> str:
    start = doc.index("## App ↔ CLI parity")
    end = doc.index("\n## ", start + 1)
    return doc[start:end]


def table_commands(section: str) -> list[str]:
    """Each `voice-hub …` in the table's Command column, options dropped."""
    commands = []
    for row in section.splitlines():
        if not row.startswith("| ") or row.startswith("| Where") or row.startswith("|---"):
            continue
        cells = [cell.strip() for cell in re.split(r"(?<!\\)\|", row)[1:-1]]
        if len(cells) != 3:
            continue
        for code in re.findall(r"`(voice-hub [^`]+)`", cells[2]):
            words = [w for w in code.replace("\\|", "|").split()[1:] if not w.startswith("-")]
            commands.append(" ".join(words))
    return commands


def expand(words: list[str]) -> list[list[str]]:
    """`models download|verify <id>` → one command per alternative."""
    variants: list[list[str]] = [[]]
    for word in words:
        choices = word.split("|") if "|" in word and not word.startswith("<") else [word]
        variants = [variant + [choice] for variant in variants for choice in choices]
    return variants


class CLIParityTests(unittest.TestCase):
    def setUp(self) -> None:
        for path in (CLI_HELP, CLI_DOC):
            if not path.is_file():
                self.skipTest(f"{path.relative_to(REPOSITORY_ROOT)} is not in this tree")
        self.section = parity_section(CLI_DOC.read_text(encoding="utf-8"))

    def test_every_button_and_switch_is_in_the_parity_table(self) -> None:
        titles = ui_titles()
        self.assertGreater(len(titles), 40, "the app's controls were not found")
        missing = sorted(f"{title} ({', '.join(sorted(set(files)))})" for title, files in titles.items()
                         if f"**{title}**" not in self.section)
        self.assertEqual(missing, [], "app controls without a row in docs/CLI.md 'App ↔ CLI parity'")

    def test_every_command_in_the_table_exists(self) -> None:
        paths = command_paths(CLI_HELP.read_text(encoding="utf-8"))
        self.assertGreater(len(paths), 40, "the help table was not found")
        commands = table_commands(self.section)
        self.assertGreater(len(commands), 30, "the parity table was not found")
        unknown = []
        for command in commands:
            for words in expand(command.split()):
                # A known command path must start the words, e.g.
                # "settings set interface.theme <value>" → "settings set".
                if not any(" ".join(words[:n]) in paths for n in range(len(words), 0, -1)):
                    unknown.append(" ".join(words))
        self.assertEqual(unknown, [], "parity table commands that voice-hub does not have")

    def test_the_new_parity_commands_exist(self) -> None:
        help_source = CLI_HELP.read_text(encoding="utf-8")
        paths = command_paths(help_source)
        for path in ("cli status", "cli install", "cli remove", "app relaunch", "pair", "update check"):
            self.assertIn(path, paths)
        for flag in ("--cancel", "--open", "--selection", "--to-file", "--api-key-file"):
            self.assertIn(flag, help_source)

    def test_the_speech_server_list_has_its_commands(self) -> None:
        """#103: Settings → Models → Speech servers, from the command line."""
        help_source = CLI_HELP.read_text(encoding="utf-8")
        paths = command_paths(help_source)
        for sub in ("list", "found", "add", "pair-again", "rename", "move", "address", "remove", "remove-key",
                    "reset", "check"):
            self.assertIn(f"servers {sub}", paths)
        for flag in ("--code", "--code-file", "--link", "--link-file", "--key-file", "--seconds", "--server-id"):
            self.assertIn(f'"{flag}"', help_source)
        self.assertNotIn("issues/103", self.section, "the parity table no longer waits for #103")


if __name__ == "__main__":
    unittest.main()
