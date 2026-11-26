# Developer ID signing and notarization

Voice Hub releases starting with 1.6.62 use this route: Apple Developer ID
Application signing, Apple notarization and a stapled DMG ticket. Signing a build does not notarize it. Follow the release checks below before
distributing an artifact.

## One-time local setup

The account holder needs a **Developer ID Application** certificate/private key
and a locally stored `notarytool` credential profile. An Apple Development or
App Store certificate is not a substitute. Enter account secrets and verification
codes locally in Apple’s tools, not in a repository, chat or receipt. The profile name and team
identifier are references, not the credentials themselves.

## Managed release build

Use `python3 scripts/bounded_build.py run`; resolve any pending artifact through the build manager first.
The existing configuration and **8 GiB full-build reservation** remain in force.
Its fingerprint includes the explicit distribution mode, certificate selector,
team, submission switch and credential-profile reference. Give a new distributed build a new version.

Set these non-secret references locally before the managed invocation:

- `VOICEHUB_DISTRIBUTION_MODE=developer-id`
- `VOICEHUB_DEVELOPER_ID`: exact certificate SHA-1 or full Developer ID label
- `VOICEHUB_DEVELOPER_TEAM_ID`: explicit Apple team identifier
- `VOICEHUB_NOTARIZE=0` (default): **no Apple artifact submission**
- Only after upload authorization: `VOICEHUB_NOTARIZE=1` and
  `VOICEHUB_NOTARY_PROFILE`: name of the already stored local credential profile.

The distribution route checks identity/team before the expensive build, creates
an embedded input with the existing builder, and signs a **new staged copy**.
Every Mach-O (including Python, extension modules, FFmpeg/Whisper and libraries)
is signed inside-out with secure timestamps and hardened runtime. Widget sandbox
entitlements are retained from the reviewed file. The app receives only the audio
input entitlement, not blanket JIT/library-validation/debug exceptions. Real
signed STT/TTS tests must establish whether any narrowly justified exception is
needed; do not assume those tests already passed.

The original runtime manifest must verify before signing. Signing legitimately
changes runtime bytes, so only the staged runtime's complete SHA256SUMS is
refreshed and verified before sealing the outer app. The original input remains
unchanged. The signed app's team, timestamp, runtime flags and nested signatures
are checked. A protected/current input is never re-signed in place.

With explicit submission, an accepted JSON result is required before app stapling,
validation and Gatekeeper assessment. The staged app is then packaged with the
existing model exclusion, deployment-target, corresponding-source, license,
privacy and size gates. A new DMG copy is signed, submitted, stapled and validated;
its final checksum is regenerated. Without submission, it remains an explicitly
**not notarized** Developer ID build. Never call signing alone notarization.

## Standalone bounded staging tools

`python3 scripts/developer_id_release.py --help` describes three explicit commands:
`check`, `prepare`, and `notarize-dmg`. `prepare` requires distinct input/output app
paths; `notarize-dmg` requires a new output and explicit `--submit`. Neither changes
input bytes. Installed application paths, symlinks and existing output are refused.
Staging uses the repository storage guard on the output filesystem, reserving at
least 4 GiB (more for large copies). This is additional-copy staging, not a lowered
reservation for the native build. The managed route remains the normal entrypoint;
standalone commands are not permission for a second pending build or to
bypass the registry's protections.

## Required final evidence

Offline fixture tests do not verify a real signature or notarization result. Before distribution, seal a new versioned exact artifact
with the actual identity, Apple acceptance/tickets and Gatekeeper checks; inspect
publisher identity exposure without relaxing privacy for unrelated paths/data.
Reconcile the corresponding-source kit with the final runtime bytes. Exercise
real large-v3/Kokoro, API, fresh-launch GUI, widget and permissions after signing.
Changing publisher may require renewed Microphone/Accessibility/Keychain approval;
never reset TCC or delete settings/models automatically. Keep the installed working
app untouched until its replacement is explicitly authorized.
