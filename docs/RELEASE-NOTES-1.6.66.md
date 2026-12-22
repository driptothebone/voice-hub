# Voice Hub 1.6.66

- The **Mic**, **Do Not Disturb** and **Spotlight** keys on recent Mac keyboards can be one-press Macros shortcuts. Click a slot and press the key on its own, or choose it under **Special key**. The key's macOS function, such as Dictation, does not work while it is assigned; it comes back when you clear the shortcut or quit Voice Hub.
- If you already remap one of these keys to F13–F20 with `hidutil`, Voice Hub reuses that mapping and never changes it. To let Voice Hub manage the key, remove your remap and restart the Mac first.
- On a Japanese (JIS) keyboard, choose the key under **Special key** instead of pressing it.
- The same keys work from the command line: `voice-hub settings set shortcuts.dictation.1 mic` (or `dnd`, `spotlight`).
