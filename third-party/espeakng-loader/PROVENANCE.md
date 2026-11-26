# eSpeak native library provenance

This records inspection of the Voice Hub 1.4.1 (20) candidate. It does not claim a new native build or a reproducibility attestation.

## Byte matches

- PyPI wheel: `espeakng_loader-0.2.4-py3-none-macosx_11_0_arm64.whl`.
- Wheel SHA-256: `d27cdca31112226e7299d8562e889d3e38a1e48055c9ee381b45d669072ee59f`, verified against PyPI metadata before inspecting it.
- All 368 files under the wheel's `espeakng_loader/` package match the installed candidate byte-for-byte. No library-signature normalization was needed.
- Native upstream asset: `espeak-ng-libs-macos-arm64.tar.gz` from [loader release v0.1.0](https://github.com/thewh1teagle/espeakng-loader/releases/tag/v0.1.0).
- Native archive SHA-256: `092974de511494a43882b1fd6efd7aa81e7818499c67ca0bf20e31448b01da22`.
- `libespeak-ng.1.52.0.dylib` SHA-256: `bb635eee1ee9c456f4a5cf06fb6cb352ecdd4d61e1951743b423ef22bb57f470`, identical in the native archive and the candidate.
- The native asset was created 2025-01-17 at 01:20:38 UTC. The 0.2.4 arm64 wheel was uploaded at 01:22:40 UTC that day.

## Source and recipes

The adjacent `build.sh`, `native-build.yml`, `wheel-build.yml`, and `LICENSE` are copied from MIT-licensed upstream commit `0ddc87adf77e5850d7eeb542ac8a87d421b64daa`, whose package version remains 0.2.4. They record the native and wheel assembly procedures. The historical workflow at `451c30c88c7f7c0067a4f8963f4c95bd99932e8a` (last native workflow change before wheel publication) was also inspected: both versions explicitly clone eSpeak NG tag `1.52.0`, use the same macOS shared-library CMake flags, and build language data separately with intonation compilation enabled. The included recipes are the later licensed copies, not an assertion that the historical CI ran their exact revision. Later recipe changes include Linux-specific flags and diagnostic output. The wheel workflow packages the resulting native archive and data.

The corresponding-source archive supplied by Voice Hub is `espeak-ng-1.52.0.tar.gz`, SHA-256 `bb4338102ff3b49a81423da8a1a158b420124b055b60fa76cfb4b18677130a23`.

The recorded upstream wheel workflow uses a moving `latest` download URL. Do not use that URL as a new release input without checking the hashes above. The historical workflow run/attestation was not available through the upstream Actions API at review time. Matching native bytes and the historical recipe support the source mapping but are not a byte-reproducible rebuild claim.

## Using this material

The YAML files preserve the upstream recipe as evidence, not runnable Voice Hub CI configuration. Do not enable their publication jobs. To inspect/rebuild native components, use a separate writable workspace, expand the supplied eSpeak source archive, and follow the native CMake commands in the recorded recipe. The `build.sh` expects a sibling directory named `espeak-ng`; its relative output cleanup is part of the upstream recipe and must never run in an installed app or model store.

eSpeak NG itself remains GPL-3.0-or-later. The adjacent MIT license applies to the loader project's own build/packaging code, not to eSpeak. Retain the complete eSpeak source archive, GPL text, recipes, and applicable dependency source when redistributing the runtime. The Python loader source is visible inside the app and is unchanged from the hashed wheel.
