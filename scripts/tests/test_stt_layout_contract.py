"""Source contract only; RenderCheck pixel/geometry acceptance is separate.

The hidden native menu remains a sizing child in Retro. Centering its narrower
CRT replacement in that size leaves a right-hand inset, unlike the primary
Dictate control. Anchor both children to the common trailing edge.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]

class STTLayoutContractTests(unittest.TestCase):
    def test_recent_replacement_uses_the_reserved_trailing_edge(self):
        source = (ROOT / "VoiceHub/Sources/VoiceCore/STTSection.swift").read_text()
        self.assertRegex(source, r"ZStack\(alignment: \.trailing\)\s*\{\s*Menu\s*\{")
        # Keep the native control and its original style/size. Standard must not
        # be redesigned while correcting the Retro replacement's position.
        self.assertIn(".menuStyle(.button)\n                    .buttonStyle(.bordered)", source)
        self.assertIn(".opacity(theme.isRetro ? 0 : 1)", source)
        self.assertIn(".controlSize(.large)\n                .buttonBorderShape(.capsule)\n                .fixedSize()", source)

if __name__ == "__main__":
    unittest.main()
