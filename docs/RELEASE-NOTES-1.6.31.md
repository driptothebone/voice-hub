# Voice Hub 1.6.31

Changes since 1.6.29, including the runtime fixes after the local 1.6.30 candidate.

## New

- **Everything from the command line.** The `voice-hub` command can now do
  everything the app shows or lets you change, without opening the window:
  transcribe and read aloud, start and stop live dictation, insert the last
  transcript, browse and clear history, retry or discard failed dictations,
  download, verify, repair and remove models, read and change every setting,
  turn network access on and off, manage API keys, check the storage used and
  check for updates, and launch or quit the app.
  It talks to the running app over a private local channel that only your user
  account can open, so it works with the HTTP API off and never needs a key on
  this Mac. Every command has `--help` and `--json` and uses documented exit
  codes, and `voice-hub settings list --json` describes every setting, so
  scripts and agents can learn the app without the docs. Commands that delete
  something need `--yes`. Install it from Settings → Local API Server →
  Install command-line tool. See
  [docs/CLI.md](https://github.com/driptothebone/voice-hub/blob/main/docs/CLI.md).
- **`voice-hub doctor`.** One command shows which macOS approvals are granted
  (Microphone, Accessibility, Automation, firewall), whether models are ready,
  whether network access is open and why not, and whether a local agent can
  reach Voice Hub. Each problem comes with the exact click to make. It exits
  with code 7 only when a person must act (a blocked Microphone); everything
  else is listed as a warning or a note with its fix. The command cannot click
  macOS approvals for you; doctor tells you, or the agent helping you, what to
  ask for.
- **Named API keys.** Other devices now use their own named keys instead of one
  shared access token. Create a key per device (for example `phone` or
  `desk-pi`) in Settings → Local API Server → Create key…, or with
  `voice-hub keys create`. Choose what it may do (speech to text, text to
  speech) and an optional expiry. The secret is shown once; Voice Hub keeps
  only a salted fingerprint. You can rename a key or revoke it without
  affecting the others, and see when each was last used. Keys never give
  access to settings, history, models or the access log.
- **Require a key from this Mac too.** An optional switch, off by default.
  Programs on this Mac still need no key unless you turn it on. It keeps out
  other user accounts and casual scripts, but it is not a hard wall against
  software running as you.
- **Optional large-v3-turbo model.** Settings → Models now offers Whisper
  large-v3-turbo (about 1.6 GB) next to large-v3. It is faster and slightly
  less accurate. Large-v3 stays the default, and Voice Hub uses turbo only if
  you choose it.
- **Reading speed.** Settings → Text to Speech → Speed (0.5× to 2×) for Speak,
  Speak Selection, the read-selection shortcut and voice previews.
- **Also copy each transcript to the clipboard.** An optional switch in
  Settings → Speech to Text, off by default.

## Changed

- **The shared access token is now the key `legacy-shared-token`.** If you had
  set an access token, Voice Hub imports it once as a key with that name, so
  every device and script using it keeps working with the same secret. Because
  that token was also required from this Mac, **Require a key from this Mac
  too** is turned on for you. When each device has its own key, revoke
  `legacy-shared-token`, and turn the switch off again if you no longer want
  keys on this Mac. If you never set a token, nothing changes.
- **Network switches wait for a key.** The Local network and Tailscale
  switches open only while at least one usable key exists. Otherwise they
  stay closed and say "Closed: create a key first." A fresh install still
  exposes nothing beyond this Mac.
- **Clearer refusals.** The HTTP API answers `401` with a reason
  (`missing_key`, `invalid_key`, `expired_key`, `revoked_key`) and `403
  missing_scope` when a key lacks the needed permission. These come from
  other devices, and from this Mac only when **Require a key from this Mac
  too** is on: otherwise a key sent from this Mac (such as a placeholder key
  from an OpenAI-style tool) is never refused. The access log now records the
  key name and the result of each request, never the secret.
- Local integrations that call `http://127.0.0.1:8788` without a key, such as
  Hermes voice adapters, keep working unchanged.

## Fixed in 1.6.31

- Helper timeouts tolerate already-exited child processes awaiting reaping instead of misreporting cleanup failure.
- The Linux source service returns `503` for connection bursts instead of silently closing the connection. Linux is not included in the macOS DMG.

## Install and licensing

Install, signing certificate and licensing are the same as 1.6.29: drag the app
to Applications and download a Whisper model from Settings → Models (large-v3,
3.1 GB, or the optional large-v3-turbo, about 1.6 GB). Upgrading from 1.6.29
keeps your macOS approvals. Read-aloud works out of the box.
