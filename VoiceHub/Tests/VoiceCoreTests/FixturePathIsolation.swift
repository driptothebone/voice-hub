#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Isolation guard for native fixtures run by scripts/check-busy-navigation.py.
///
/// Both sides go through the same `realpath(3)`, so a symlinked temp root
/// compares equal to its target. On macOS, TMPDIR is /var/folders/... and /var
/// is a symlink to /private/var: the script passes the resolved
/// /private/var/... root, while `homeDirectoryForCurrentUser` reports
/// /var/... (#71). A path that resolves outside the root is still refused,
/// including one that leaves through a symlink inside the root.
enum FixturePathIsolation {
    /// `path` with every symlink resolved. When the leaf does not exist yet
    /// (e.g. api-keys.json before the first key), its deepest existing parent
    /// is resolved and the missing names are appended. Returns nil for a
    /// relative path, an unresolvable path (including a dangling symlink), or
    /// a missing part that is "." or "..", so callers refuse it.
    static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var existing = path
        var missing: [String] = []
        // Split on "/" by hand: URL would reinterpret a trailing "..".
        while existing != "/", !entryExists(existing), let slash = existing.lastIndex(of: "/") {
            missing.insert(String(existing[existing.index(after: slash)...]), at: 0)
            existing = slash == existing.startIndex ? "/" : String(existing[..<slash])
        }
        guard !missing.contains("."), !missing.contains(".."),
              let resolved = realpath(existing, nil) else { return nil }
        defer { free(resolved) }
        var result = String(cString: resolved)
        for name in missing where !name.isEmpty {
            result += (result.hasSuffix("/") ? "" : "/") + name
        }
        return result
    }

    /// True only when `path` resolves strictly below `root` (not to `root`
    /// itself). The root must exist; unresolvable paths are refused.
    static func isInside(_ path: String, root: String) -> Bool {
        guard root.hasPrefix("/"), entryExists(root),
              let canonicalRoot = canonicalPath(root), canonicalRoot != "/",
              let canonical = canonicalPath(path) else { return false }
        return canonical.hasPrefix(canonicalRoot + "/")
    }

    /// Exists, or is a symlink (even a dangling one, which realpath refuses).
    private static func entryExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }
}
