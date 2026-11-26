#ifndef VOICECORE_TEST_ISOLATION_H
#define VOICECORE_TEST_ISOLATION_H

/// Linux VoiceCoreTests only (see Package.swift). Before the test runner's
/// `main`, and so before any `Paths` static is read, the runner gets its own
/// temporary `VOICEHUB_APP_SUPPORT_DIR` unless the caller already set one.
/// Every data path (settings, keys, models, the diagnostic log) derives from
/// it, so `swift test` never reads or writes `~/.local/share/voicehub`.
///
/// The folder this process created, or NULL when the caller chose
/// `VOICEHUB_APP_SUPPORT_DIR` itself. It is removed when the runner exits.
const char *voicehub_test_isolated_data_dir(void);

#endif
