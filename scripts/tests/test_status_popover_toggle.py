"""Native AppKit close/reopen seam, not physical status-item delivery.

Reads the actual delegate's animation setting and replays its show/performClose
sequence against a real NSPopover. No Swift build or installed app is involved.
"""
import json
import pathlib
import re
import subprocess
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
DELEGATE = ROOT / "VoiceHub/Sources/VoiceCore/VoiceAppDelegate.swift"

@unittest.skipUnless(sys.platform == "darwin", "requires native AppKit")
class StatusPopoverToggleTests(unittest.TestCase):
    def check_toggles(self, interval):
        source = DELEGATE.read_text()
        settings = re.findall(r"popover\.animates\s*=\s*(true|false)", source)
        self.assertEqual(len(settings), 1, "one production animation policy")
        # Keep the fixture tied to the actual production branch, not a different
        # desired-state implementation that could conceal the animation race.
        self.assertRegex(source, r"if popover\.isShown\s*\{\s*popover\.performClose\(nil\)")
        self.assertIn("popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)", source)
        result = subprocess.run(
            ["/usr/bin/osascript", "-l", "JavaScript",
             str(ROOT / "scripts/fixtures/StatusPopoverToggle.js"), settings[0], str(interval)],
            capture_output=True, text=True, timeout=30, check=True)
        rows = json.loads(result.stdout)
        self.assertEqual(len(rows), 12)
        self.assertEqual([r for r in rows if r["shown"] != r["expected"]], [],
                         "every click must alternate open/closed, including during a previous close")

    def test_toggle_every_50ms(self):
        self.check_toggles(0.05)

    def test_toggle_every_120ms(self):
        self.check_toggles(0.12)

if __name__ == "__main__":
    unittest.main()
