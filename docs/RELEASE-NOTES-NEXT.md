# Voice Hub 1.6.65

For Apple-silicon Macs running macOS 14 or later.

- The desktop player keeps dictation, playback, and the live recording meter in view while work queues below. Open **Recent** for timestamped, one-line transcript previews. The menu-bar popover is unchanged.
- The Mic, Do Not Disturb and Spotlight keys on recent Mac keyboards can be one-press Macros shortcuts. Voice Hub maps the key to a free F13–F20 key while it runs, keeps the same F-key after a restart, and removes the mapping when you clear the shortcut or quit; the key's macOS function does not work while it is assigned.
- Dictation on this Mac and on Mac and Linux speech servers uses the same Whisper safeguards. Long repeated passages are retried at pauses; the retry replaces the first transcript only when it supports the spoken repetitions and preserves or recovers the ending.

- Dictate into other apps, transcribe audio files, and read text aloud. Download Whisper and Kokoro from **Settings → Models**; models are not bundled.
- Use the `voice-hub` command or the optional HTTP API to integrate with scripts and agents. Remote devices can pair with a one-time code or use a named key with limited scopes.
- Failed captures with partial audio remain available to retry after a restart. Failed captures with no audio are cleared at launch.

See the [installation guide](INSTALL.md) and [agent setup guide](AGENT-SETUP.md).
