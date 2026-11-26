# Bounded build and artifact storage

The normal local release entry point is:

```sh
python3 scripts/bounded_build.py run
```

Run from the repository root. This is build-only: no install, launch, publication,
credential change, shared-service change or cleanup scheduler. The low-level build scripts are called by the managed build.
They have the same 30 GiB warning / 20 GiB hard start floor. Native dependency
builders remain explicit prerequisites; their existing verified outputs are
fingerprinted and reused by the managed package pipeline, not rebuilt for every run.
See [NATIVE-INPUTS.md](NATIVE-INPUTS.md) for the portable, pinned native-input
recipe and the distinction between build inputs, release inputs and user models.

## Identity and ownership

`scripts/bounded-build.json` names the command, output, temporary packaging copies,
verification commands, explicit dependencies, toolchain and operation headroom.
The fingerprint includes Git HEAD, tracked **and nonignored untracked** source
bytes/modes/deletions, configuration/arguments, platform, toolchain command output,
and the effective allowlisted environment. Explicit external inputs are hashed;
model files and their parent stores are never cleanup targets. Environment values
are hashed in identity, not dumped in receipts. Inherited GitHub tokens are not
forwarded. An unset required dependency override fails before building.

Voice Hub's downloadable configuration requires explicit `VOICEHUB_FFMPEG_ROOT`, `VOICEHUB_WHISPER_RUNTIME_ROOT`,
`VOICEHUB_SNDFILE_RUNTIME_ROOT`, and `VOICEHUB_CORRESPONDING_SOURCE`. For distribution use the [Developer ID route](DEVELOPER-ID.md). For a local build,
`VOICEHUB_SIGN_IDENTITY=-` selects ad-hoc signing; do not distribute that build.
Optionally set `VOICEHUB_SIGN_KEYCHAIN` to the absolute path of the keychain that
holds that identity; codesign then signs from exactly that keychain, and the build
stops early if the identity is not in it.
It hashes no model weights: the app embeds none (Kokoro and Whisper are in-app
downloads), so `VOICEHUB_MODELS_ROOT` is not a release input.

Each repository/configuration has one shared registry in `.tic-tools-builds/`
beside the canonical repository, keyed by Git common-directory identity plus
configuration name. Worktrees of the same repository share the registry and its lock. `--store` is an explicit testing/custom-location
override. No artifact is adopted
from legacy paths automatically: a pre-existing unowned output causes refusal.

A successful build records one **pending artifact** only after the verification commands
and the input-stability check pass. Matching inputs rehash/reverify that artifact
and return `REUSED` without executing the builder. A failure is never cached as a
verified artifact. If the inputs change, the pending artifact blocks a build until it is
accepted or rejected. Existing installed/accepted artifacts outside this registry
are never moved, replaced, retired or inferred from version/mtime.

## Accept, reject or clean up an artifact

```sh
python3 scripts/bounded_build.py status
python3 scripts/bounded_build.py identity
# To accept the exact verified artifact:
python3 scripts/bounded_build.py accept --fingerprint EXACT_FINGERPRINT
# Or explicit rejection, which changes eligibility but deletes nothing:
python3 scripts/bounded_build.py reject --fingerprint EXACT_FINGERPRINT
# Inspect the exact set of generated paths:
python3 scripts/bounded_build.py plan
# Only after approval of that exact plan:
python3 scripts/bounded_build.py clean --approval EXACT_APPROVAL_SHA256
```

Acceptance means **local artifact acceptance**, never deployment. It moves bytes
into the registry's current slot, preserving the versioned filename. A prior
current becomes superseded; no third build may begin until its reviewed closeout.
Default retention is one current plus one pending artifact. A rejected or failed
build also requires closeout before the next build. Declared packaging scratch
is eligible after verification, not retained indefinitely. The plan is a
state/content-bound approval manifest; the current and pending artifacts never appear in it.
Required source/license material and useful bounded compiler caches stay separate.

Cleanup is limited to registered generated paths. It checks unchanged hashes,
tracked-source exclusion, active process references, open files via `lsof`, and
no symlinks/hardlinks/special files. Unknown paths, moved data, foreign worktrees,
active locks and interrupted ownership fail closed. All workers must use the
manager; it is not a filesystem sandbox against an arbitrary external process
racing a raw build. An interrupted `pending` state requires explicit inspection,
not guessed stale-PID deletion. A symlink-bearing artifact likewise needs an
explicit owner-reviewed alternative; this conservative manager never traverses
or unlinks symlinks. Do not change the safety rules just to make cleanup pass.

## Headroom and closeout

Warn below 30 GiB; refuse bulk work below 20 GiB. The managed command additionally
reserves the configured operation estimate above that floor. This is a fixed
local policy; it creates no background service. No
ambient environment override silently bypasses the hard floor.

Keep a compact receipt: source SHA, input fingerprint, result, artifact hash, focused
logs/tests and necessary screenshots. The build manager does not import or
delete artifacts outside its registry.

## Focused verification

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -p test_bounded_build.py -v
```

The suite uses real sandbox Git repositories and actual tiny builder/verifier
subprocesses. It exercises unchanged-input reuse, changed-input rebuild, protection,
locking, rejection/promotion, exact cleanup approval, open-file refusal and headroom.
Those tests do not claim a new product build or a new installed-app runtime pass.
