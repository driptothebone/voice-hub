# Contributing

## How work happens here

- **Every change starts from an issue.** One issue is one fixable thing, written as *What's wrong / Done when / Scope* (the **Task** template).
- **Labels:** priority `P1` (broken, or blocks a release), `P2`, `P3`; who `agent-ready` (scoped so an agent can do it alone), `owner` (needs a decision from the maintainer), `owner-test` (needs the maintainer to try it); state `verify` (fixed, needs a check on a real install), `hold` (don't start or merge), `idea` (parked); scope `all-apps`, `linux`; `release` (a release checklist); `t3` (claimed: someone is already working on it).
- **One branch and one pull request per issue.** `main` is protected: a pull request and a green CI run are required, so `main` can always be released.
- **Link the issue in the pull request.** Use `Refs #N` when the fix must be seen working in the installed app; the issue then gets `verify` and is closed after that check. Use `Fixes #N` only when the merged change is its own proof (tests, docs, CI).
- **Close an issue only with proof:** a merged fix with a test, or the fix seen working on a real install.
- **Releases:** each app releases on its own, as a `vX.Y.Z` tag and a GitHub Release with the signed, notarized DMG and checksums, tracked by one `release` issue. Changes labeled `all-apps` may ship as a coordinated release of all four apps.
- **This repository is public.** Keep personal paths, machine names, network addresses, account details and screenshots of real sessions out of issues, pull requests, commits and logs.

## Before editing

1. Read `README.md`, `docs/ARCHITECTURE.md`, and the area-specific tests.
2. Keep API wire values stable (see API compatibility below).
3. Do not commit model weights, runtime environments, generated app bundles, credentials, machine paths, or private session artifacts.
4. Add a regression test before changing behavior. For a development app, see [Build from source](README.md#build-from-source).

## Quality gates

Run these gates on macOS. For the experimental Linux server, also run the checks in [linux/README.md](linux/README.md#developing) on Linux:

```bash
cd VoiceHub
swift test

cd ..
python3 -m compileall -q scripts
python3 scripts/audit-public-tree.py
python3 -m unittest discover -s scripts/tests -v
```

Run `./scripts/bootstrap-models.sh --stt --plan` when changing setup or model
metadata; plan mode must not create the selected model root. Before publishing, test the allowlisted export without development history. See
[the release checklist](docs/PUBLIC-RELEASE.md).

For macOS UI changes, build and launch the real app, then perform the checks in `docs/QA.md`. A passing package test is not visual verification.

## API compatibility

The following strings are wire contracts and must not be renamed casually:

- HTTP job states: `queued`, `running`, `done`, `failed`;
- kinds: `stt`, `tts`;
- engines: `whisper`, `kokoro`, `piper`;
- endpoints documented in `docs/API.md`.

Additive JSON fields are preferred. Breaking changes require a documented migration and matching tests.

Keys, the control channel and the `voice-hub` command have their own rules (details in `docs/ARCHITECTURE.md` and `docs/CLI.md`):

- API keys are stored only as a salted hash; the secret is shown once, at creation, and never logged or returned again.
- A key grants only the `stt` and `tts` scopes and access to the shared discovery and status routes documented in the API reference. Settings, history, models, the dictation queue and the access log never get HTTP routes.
- The control channel stays a Unix socket (folder 0700, socket 0600, same-user peer check). Never add a TCP or loopback-HTTP admin listener.
- `--json` output is a stable contract: add fields, do not rename or remove them. New errors map to an existing exit code.
- A new setting needs a registry entry (`SettingsRegistry.swift`), EN/FR strings and a row in the `docs/CLI.md` settings table; a new command needs help text and a `docs/CLI.md` entry. `scripts/tests` checks both.

## Models and dependencies

- Whisper `large-v3` remains the default unless a product decision changes it.
- Smaller Whisper models are optional choices, not silent default replacements.
- Kokoro is the primary TTS engine.
- Explicit voice requests must resolve strictly; never substitute another speaker silently.
- New bundled assets require verified upstream license and training-data provenance.

Update `THIRD-PARTY-NOTICES.md` and corresponding-source documentation whenever a bundled version changes. Do not vendor whatever happens to be first on `PATH` into a release.

## Code style

Prefer standard-library and platform APIs over new dependencies. Keep model invocations in subprocess boundaries. Preserve durable recordings until the queue reaches a terminal outcome. Avoid broad rewrites when a small root-cause fix is sufficient.
