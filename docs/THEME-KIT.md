# Shared theme maintenance

Voice Hub maintains the shared kit at `VoiceHub/Sources/TicToolsTheme/`.
Visualizer, Voice Hub, Services Hub and Snippet Bar remain independently buildable;
other apps vendor their own copies, not a package path into another checkout.
Existing app-specific variations are intentional until separately reviewed.

The kit includes Press Start 2P under the OFL and uses scaled Retro backdrop
radii on small surfaces. See `TicToolsThemeKit.version` and `scripts/theme-kit.lock`
for the version and content fingerprint.

## Maintenance contract

- Edit shared production code here; exercise the shared regressions in
  `VoiceHub/Tests/TicToolsThemeTests/`. They cover preferences, Reduce Motion,
  four-brand accents/backdrops, semantic status contrast, font/title geometry,
  Retina pixel alignment, logo/icon rendering, Standard native-control parity,
  theme identity and detached Retro menus. No prototype family brand is required.
- A production kit change requires a reviewed version bump in
  `TicToolsThemeKit.version`, then `python3 scripts/check_theme_kit_drift.py --write-lock`.
  Test-only/documentation changes do not change that version or lock.
- Run `python3 scripts/check_theme_kit_drift.py --verify-lock` before adoption.
- Compare another checkout read-only:
  `python3 scripts/check_theme_kit_drift.py /path/to/app --vendored path/to/TicToolsTheme --json`.
  The vendored path is relative to that checkout (or absolute). Exit codes: 0
  matches, 1 drift, 2 invalid/missing copy. Drift is evidence, not authority to copy.
- Approved adopters copy the complete kit, including `Resources/`, and declare
  both `.copy("Resources/PressStart2P-Regular.ttf")` and
  `.copy("Resources/PressStart2P-OFL.txt")` on their SwiftPM target. Preserve the
  licence; do not depend on a retired checkout or installed app resource.

## Focused tests

After checking available disk space, run on macOS 14+:

```sh
cd VoiceHub
swift test --filter 'ThemePreferencesTests|StandardAccentTests|BrandTests|PixelTitleTests|KitLockTests|SweepSwitchDisplayTests|StatusDistinctnessTests|LogoAndIconTests|ThemeRootRenderTests|ThemeIdentityTests|TitleMatchesAppsTests|StandardControlsAreNativeTests|RetroMenuPresentationTests|BackdropScaleTests'
```

SwiftPM may compile other application targets even with a test filter. For a
kit-only check, a disposable SwiftPM package in an ignored build directory
can symlink the exact kit and test directories and declare only `TicToolsTheme`
and `TicToolsThemeTests` with the same two resources. `KitLockTests` resolves the
source symlink back to this checkout. Keep the scratch manifest/caches outside
tracked source; do not copy installed apps.

Rendering tests use synthetic AppKit/SwiftUI views, not screenshots of a user’s desktop. Menu fixtures are invisible/nonactivating and inject only local events.
The accessibility-tree test can explicitly skip when AppKit exposes no SwiftUI AX
children; that does not prove live VoiceOver acceptance. No render experiment,
screenshot corpus or preview executable is needed to maintain this kit.
