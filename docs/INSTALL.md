# Install Voice Hub for macOS

The Voice Hub app is available for macOS (Apple silicon, macOS 14 or later).
To run an experimental headless speech server on Linux, see
[Voice Hub on Linux](../linux/README.md).

Starting with 1.6.62, releases are signed with an Apple Developer ID Application
certificate and notarized by Apple. The notarization ticket is stapled to the
DMG. If you upgrade from a build signed with a different certificate, macOS may
ask again for Microphone and Accessibility approvals. Voice Hub does not require
Homebrew, Xcode, Python setup or Apple Developer membership.

1. From [GitHub Releases](https://github.com/driptothebone/voice-hub/releases), download
   the Apple-silicon DMG and its matching `.dmg.sha256` file. In Terminal, from
   the folder with both downloads, run the commands below. If `dmg` is blank,
   put the exact downloaded DMG filename between the single quotes first.

   ```sh
   dmg=''
   shasum -a 256 -c "$dmg.sha256" &&
     spctl -a -t open --context context:primary-signature -vv "$dmg"
   ```

   Continue only if the checksum says `OK` and Gatekeeper reports `accepted`
   with `source=Notarized Developer ID`.
2. Open the DMG and drag Voice Hub to Applications. Do not replace an existing
   installation unless you intend to upgrade it. Eject the DMG, then open the
   copied app from Applications, not from inside the disk image.
3. If macOS asks whether you want to open an app downloaded from the internet,
   click **Open**. If macOS still blocks the app, stop and ask the publisher for help.
   Do not override a failed signature, Gatekeeper assessment or malware warning,
   remove quarantine, or bypass an administrator’s policy.
4. Voice Hub opens its full Dashboard window. Its menu-bar panel provides quick
   speech controls; Dashboard opens the window and the gear opens its Settings.
   Settings → Appearance → Show in Dock and Show in menu bar are independent; both
   may be off. Reopen from Finder/Spotlight or run `voice-hub app open` to show
   the window again without changing either switch.
5. No speech model is inside the DMG. If the selected Whisper model or Kokoro is missing, the panel shows
   an orange line, “Speech models missing — download in Settings”; click it.
   In Settings → Models, download what you need, each with its own button:
   Kokoro read-aloud model → Download 354 MB (reading aloud), and Whisper
   large-v3 model → Download 3.1 GB (dictation). Keep an internet connection
   and sufficient free storage (at least 3.7 GB for a fresh large-v3; repairing
   an existing copy temporarily needs room for both). The app checks the exact
   byte count and SHA-256 of every file before activation in your Application
   Support model store. Wait for the download to finish and the model row to say it is ready. If you already have the models in that store (an earlier version
   or `scripts/bootstrap-models.sh`), nothing needs downloading.
   If you prefer a lighter model, the optional Whisper large-v3-turbo row offers
   Download 1.6 GB: faster and slightly less accurate. Large-v3 stays the
   default; to use turbo, pick it in Settings → Speech to text → Model (or run
   `voice-hub settings set stt.model large-v3-turbo`). Voice Hub never switches
   models on its own.
6. **Verify** checks files already on disk. **Repair** checks and downloads a
   replacement only if verification fails. The **Download** button appears when
   no model file is present. Interrupted
   downloads restart on retry; this release does not promise resumable transfer.
7. **Try dictation:** focus a text field in another app, then start with **F16**
   or **Dictate** from the menu-bar panel. Grant **Microphone** when macOS asks.
   Start again if needed, speak, then press **F16** again or click **Stop &
   Transcribe**. If Voice Hub asks for **Accessibility**, turn it on in **System
   Settings → Privacy & Security → Accessibility** for direct insertion and
   destination checks. If needed, use **Copy Last** and paste yourself.
8. **Try read-aloud:** type or paste a sentence into Voice Hub and click **Speak**.
   To read the selection in another app instead, clear the box and use **Speak
   Selection**; selection capture needs Accessibility and **Automation → System
   Events**. See [macOS approvals](PERMISSIONS.md).
9. The optional HTTP server is off by default and, when on, serves this Mac
   only. Letting other devices in is a separate choice: they need a named API
   key for speech requests. The remote switches stay closed unless a usable key
   exists or a pairing code is waiting. See
   [API.md](API.md#named-api-keys).

The app normally links its bundled `voice-hub` command on launch. If the command
is not found, see [CLI setup](CLI.md#install); no HTTP API is needed.
`voice-hub doctor` reports permissions and what to do next. For help using a
coding agent, see [Agent setup](AGENT-SETUP.md).

Apple's official instructions:
https://support.apple.com/en-us/102445
https://developer.apple.com/news/?id=saqachfa

The first-open confirmation is separate from the checksum and Gatekeeper checks.
Only you can approve opening the downloaded app.
