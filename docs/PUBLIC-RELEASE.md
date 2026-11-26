# Public release policy

Each Voice Hub release is a **downloadable Apple-silicon application**. Publication of a version is blocked until the exact DMG, checksum, source snapshot, licenses, corresponding source, and verification receipt are sealed together and the packaged app has passed real STT, TTS, API, UI, mount/copy, and signature checks.

## Downloadable release gate

Before publishing, the release must:

1. come from the explicit public allowlist and contain no private Git history;
2. start the public repository from one new root commit on the first release;
3. carry one consistent version in the app, DMG name and release tag, keep bundle ID `com.driptothebone.voicehub`, and loopback-first listener behavior;
4. bundle no model weights: Kokoro and the exact Whisper `large-v3` model are both downloaded in-app from the pinned manifest and verified by size and SHA-256 before use (`make-dmg.sh` refuses an app that carries a `models` folder or a Kokoro/Whisper weight file); machine-discovered optional models are excluded;
5. include hash-locked Python packages, the immutable Whisper runtime, the audited LGPL FFmpeg/FFprobe build, notices, and exact corresponding source, while keeping the final DMG below 2 GiB;
6. pass Swift, release-tool, package-build, signature, complete runtime-manifest, privacy, secret, binary, Mach-O, architecture, and symlink checks;
7. demonstrate, after downloading the models in the packaged app, real `large-v3` STT and Kokoro TTS, plus the first-launch state with no models (orange notice, Download rows, `/tts` 503 "kokoro not installed"), API behavior, port-collision reporting, UI launch, DMG mount, drag-copy, and post-exercise signature continuity;
8. publish no private path, endpoint, token, log, recording, signing material, or operator note in either source or binary.

The development app from `VoiceHub/build.sh` is not a release artifact. Use the [managed Developer ID build](DEVELOPER-ID.md), which embeds the runtimes, signs and notarizes the staged app, packages it, then signs, notarizes and staples the DMG.

## Distribution boundary

Starting with 1.6.62, releases are Apple-silicon only, signed with an Apple
Developer ID Application certificate, and notarized by Apple. The DMG carries
its stapled notarization ticket. See [DEVELOPER-ID.md](DEVELOPER-ID.md) for the
signing and notarization procedure. Verify the checksum and Gatekeeper assessment
of each exact DMG as shown in [INSTALL.md](INSTALL.md). Do not claim Intel or
universal support without matching artifact and verification evidence.

Publish only after the checks pass for the exact DMG and source snapshot. Enable GitHub’s private vulnerability reporting and verify it is available to signed-in reporters.
