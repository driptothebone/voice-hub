// Gives the Linux VoiceCoreTests runner its own data folder before `main`.
//
// `Paths.appSupportDir` and everything derived from it (`diagnosticLog`,
// `modelsRoot`, the settings, key and whisper-runtime paths) are Swift
// `static let`s, read once from the process environment on first use. A
// plain `swift test` sets no override, so they resolved to the live server's
// `~/.local/share/voicehub`. Tests cannot set the variable early enough
// themselves (any test that runs first may touch `Paths`), so a constructor
// does it for the whole process. It fails closed: if no temporary folder can
// be made, the runner stops instead of falling back to the real one.
#define _XOPEN_SOURCE 700
#include "VoiceCoreTestIsolation.h"

#include <ftw.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char isolated[4096];

const char *voicehub_test_isolated_data_dir(void) {
    return isolated[0] ? isolated : NULL;
}

static int remove_entry(const char *path, const struct stat *info, int flag, struct FTW *walk) {
    (void)info; (void)flag; (void)walk;
    remove(path);
    return 0;
}

static void remove_isolated(void) {
    if (isolated[0]) nftw(isolated, remove_entry, 16, FTW_DEPTH | FTW_PHYS);
}

__attribute__((constructor))
static void voicehub_isolate_test_data_dir(void) {
    const char *chosen = getenv("VOICEHUB_APP_SUPPORT_DIR");
    if (chosen && chosen[0]) return;   // the caller picked a folder (empty counts as unset)
    const char *tmp = getenv("TMPDIR");
    if (!tmp || tmp[0] != '/') tmp = "/tmp";
    int length = snprintf(isolated, sizeof isolated, "%s/voicehub-tests-XXXXXX", tmp);
    if (length < 0 || (size_t)length >= sizeof isolated || !mkdtemp(isolated)
        || setenv("VOICEHUB_APP_SUPPORT_DIR", isolated, 1) != 0) {
        fprintf(stderr, "VoiceCoreTests: cannot create a temporary VOICEHUB_APP_SUPPORT_DIR under %s; "
                        "refusing to run against the real data folder\n", tmp);
        abort();
    }
    atexit(remove_isolated);
}
