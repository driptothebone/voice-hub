# Instructions for agents

## First step, in every session

Open and read the file `AGENTS.local.md` next to this one before you answer or do anything else, also for a small question. It has rules for this computer that you can't guess from this file, and they win where the two differ. No such file? Then carry on. Git ignores it, so never commit it.

Part 1 is for setting up voice-hub for a user. Part 2 is for changing the code in this repository.

## Part 1 — Set up or use voice-hub

Follow [docs/AGENT-SETUP.md](docs/AGENT-SETUP.md). It covers the download and its checks, the speech models, the macOS approvals only a person can give, settings, and connecting another agent or device.

The app comes with the `voice-hub` command, which can see and change everything the app can. Start with `voice-hub doctor` and `voice-hub status --json`. Ask the user before you download a model, open network access, create a key or pass `--yes`. Full reference: [docs/CLI.md](docs/CLI.md).

## Part 2 — Change the code

Work is tracked in GitHub issues. [CONTRIBUTING.md](CONTRIBUTING.md) covers issues, labels, pull requests, the checks to run and the rules for the API, keys and models. Do not add session logs or progress notes to the repository.

### Where things are

- `VoiceHub/`: the Swift package with the macOS app, the `voice-hub` command and the Linux server. Shared logic is in `VoiceHub/Sources/VoiceCore`, tests are in `VoiceHub/Tests`.
- `scripts/`: model downloads, builds, release checks and their tests in `scripts/tests`.
- `linux/`: the experimental Linux server, see [linux/README.md](linux/README.md).
- `docs/`: start with [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

### Build and test

```sh
(cd VoiceHub && swift test)
python3 scripts/audit-public-tree.py
python3 -m unittest discover -s scripts/tests
```

To build the app, see [Build from source](README.md#build-from-source). [docs/BUILD-STORAGE.md](docs/BUILD-STORAGE.md) covers the managed build: never bypass its low-space refusal, and remove its output only the way that page describes.

- Building is not permission to install, replace the installed app, publish or clean up. Ask each time.
- Tests never use the user's real settings, history, keys or models.
- `SOURCE-MANIFEST.sha256` lists the checksum of every public file. Update the line of each file you change, or the audit fails.
