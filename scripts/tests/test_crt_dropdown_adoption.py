"""Guard the production adapters; runtime semantics live in RetroMenuHarness."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]

class CRTDropdownAdoptionTests(unittest.TestCase):
    def test_grouped_voices_use_shared_crt_presentation_not_system_menu(self):
        source = (ROOT / 'VoiceHub/Sources/VoiceCore/SettingsStyle.swift').read_text()
        self.assertIn('ThemedMenuPicker', source)
        self.assertIn('groups:', source)
        self.assertNotIn('menu.popUp(', source)
        self.assertNotIn('MenuAnchor', source)

    def test_voice_group_identity_remains_app_owned(self):
        source = (ROOT / 'VoiceHub/Sources/VoiceCore/SettingsSection.swift').read_text()
        self.assertIn('appState.kokoroVoiceGroups', source)
        self.assertIn('appState.piperVoiceGroups', source)
        self.assertIn('($0.name, $0.name)', source)
        self.assertIn('($0.id, $0.displayName)', source)

if __name__ == '__main__':
    unittest.main()
