import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Throwaway preferences suites for tests and RenderCheck (#88): the one way
/// they make a `UserDefaults(suiteName:)` (`scripts/tests/test_throwaway_defaults.py`
/// fails on any other). Each suite gets a new name and `remove` takes it
/// away again.
///
/// On macOS every suite is named by an absolute path in one folder this
/// helper owns, `<temporary folder>/VoiceHub-ThrowawayDefaults/<label>.<UUID>`,
/// and cfprefsd keeps such a suite at `<name>.plist` in that folder, never in
/// `~/Library/Preferences` (#88 round 3). Deleting a file in
/// `~/Library/Preferences` always raced cfprefsd's deferred write, which put
/// it back seconds later (up to ~15 s after `synchronize()`, measured on
/// macOS 27.0.1); with path names a late write lands in the helper's folder
/// only. `remove` deletes that one file and tells cfprefsd nothing. On first
/// use in a process, files of this helper's shape older than an hour are
/// cleared from the folder.
///
/// On Linux a suite is named `<label>.<UUID>`; `remove` removes the values
/// (`removePersistentDomain`), then the file swift-corelibs keeps in the XDG
/// config folder.
///
/// Only names this helper made in this process are ever removed, and only
/// that one regular file. After `remove`, the suite's preferences objects
/// (`Suite`) drop every write: a write after the file is gone would make the
/// platform write it again.
enum ThrowawayDefaults {
    private static let lock = NSLock()
    private static var made: Set<String> = []
    private static var removed: Set<String> = []

    /// The preferences object of every throwaway suite, subclasses included
    /// (`make`/`open` take only these). Once `remove` took its suite away, it
    /// drops every write to it.
    class Suite: UserDefaults {
        /// The suite this object reads and writes.
        let throwawaySuite: String

        override init?(suiteName suitename: String?) {
            throwawaySuite = suitename ?? ""
            super.init(suiteName: suitename)
        }

        private var isRemoved: Bool { ThrowawayDefaults.isRemoved(throwawaySuite) }

        override func set(_ value: Any?, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Int, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Float, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Double, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Bool, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(value, forKey: defaultName)
        }

        override func set(_ url: URL?, forKey defaultName: String) {
            guard !isRemoved else { return }
            super.set(url, forKey: defaultName)
        }

        override func removeObject(forKey defaultName: String) {
            guard !isRemoved else { return }
            super.removeObject(forKey: defaultName)
        }

        override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
            guard !ThrowawayDefaults.isRemoved(domainName) else { return }
            super.setPersistentDomain(domain, forName: domainName)
        }

        override func removePersistentDomain(forName domainName: String) {
            guard !ThrowawayDefaults.isRemoved(domainName) else { return }
            super.removePersistentDomain(forName: domainName)
        }
    }

    /// A new suite name, recorded as this helper's: on macOS
    /// `<helper folder>/<label>.<UUID>`, on Linux `<label>.<UUID>`. For a
    /// `Suite` subclass that calls `super.init(suiteName:)` itself;
    /// otherwise use `make`. The label says which test made it (letters,
    /// digits, `.`, `-` and `_`).
    static func newSuite(_ label: String) -> String {
        precondition(isLabel(label), "not a throwaway suite label: \(label)")
        let name = "\(label).\(UUID().uuidString)"
        #if canImport(Darwin)
        let suite = "\(folder)/\(name)"
        #else
        let suite = name
        #endif
        lock.lock(); made.insert(suite); lock.unlock()
        return suite
    }

    /// A fresh, empty suite under a new name. Remove it with `remove(_:)`.
    static func make(_ label: String) -> (defaults: UserDefaults, suite: String) {
        let (defaults, suite) = make(label) { Suite(suiteName: $0) }
        return (defaults, suite)
    }

    /// The same for a `Suite` subclass: `create` gets the new name.
    static func make<Defaults: Suite>(_ label: String,
                                      _ create: (String) -> Defaults?) -> (defaults: Defaults, suite: String) {
        let suite = newSuite(label)
        guard let defaults = create(suite) else { preconditionFailure("no preferences suite named \(suite)") }
        return (defaults, suite)
    }

    /// A preferences object over a suite `newSuite` named: the first one, or
    /// a new one over the same saved values (as a relaunch reads them).
    static func open(_ suite: String) -> UserDefaults {
        open(suite) { Suite(suiteName: $0) }
    }

    /// The same for a `Suite` subclass.
    static func open<Defaults: Suite>(_ suite: String, _ create: (String) -> Defaults?) -> Defaults {
        lock.lock(); let ours = made.contains(suite); lock.unlock()
        precondition(ours, "not a throwaway suite: \(suite)")
        guard let defaults = create(suite) else { preconditionFailure("no preferences suite named \(suite)") }
        return defaults
    }

    /// Removes a suite this helper made in this process (per platform, see
    /// the notes above). A name it did not make (or already removed) is left
    /// alone. From here on its `Suite` objects drop every write.
    static func remove(_ suite: String) {
        lock.lock()
        let ours = made.remove(suite) != nil
        if ours { removed.insert(suite) }
        lock.unlock()
        guard ours else { return }
        #if !canImport(Darwin)
        // swift-corelibs: the values first (its in-process copy), then the file.
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.removePersistentDomain(forName: suite)
            _ = defaults.synchronize()
        }
        #else
        // macOS: the file in the helper's folder only, never a preferences
        // call (see above), and never a name outside that folder.
        guard isInFolder(suite) else { return }
        #endif
        removeRegularFile(suiteFile(suite).path)
    }

    /// Suites made and not removed yet in this process.
    static var unremoved: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return made
    }

    /// Whether `remove` took this suite away in this process.
    static func isRemoved(_ suite: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return removed.contains(suite)
    }

    /// Where this platform keeps the values of a suite this helper named.
    static func suiteFile(_ suite: String) -> URL {
        #if canImport(Darwin)
        // A suite named by an absolute path is kept at `<name>.plist`.
        precondition(isInFolder(suite), "not a suite in the helper's folder: \(suite)")
        return URL(fileURLWithPath: "\(suite).plist")
        #else
        // swift-corelibs-foundation: `$XDG_CONFIG_HOME`, else `~/.config`.
        let environment = ProcessInfo.processInfo.environment
        let config = environment["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".config")
        return URL(fileURLWithPath: config).appendingPathComponent("\(suite).plist")
        #endif
    }

    // MARK: The helper's folder

    /// The folder's name inside the temporary folder.
    static let folderName = "VoiceHub-ThrowawayDefaults"
    /// Files older than this in the folder are another run's leftovers.
    static let pruneAge: TimeInterval = 60 * 60
    /// At most this many folder entries are looked at per prune.
    static let pruneLimit = 10_000

    #if canImport(Darwin)
    /// macOS: the one folder every suite lives in, made (0700) and pruned
    /// on first use in this process. Stops the run if it is a link, not a
    /// folder, not this user's or open to others.
    static let folder: String = {
        let folder: String
        do {
            folder = try ownFolder(in: FileManager.default.temporaryDirectory.path)
        } catch {
            preconditionFailure("no folder for throwaway preferences suites: \(error)")
        }
        _ = prune(folder, now: Date())
        return folder
    }()

    /// Whether `suite` is a name of this helper's shape in its folder.
    static func isInFolder(_ suite: String) -> Bool {
        guard suite.hasPrefix(folder + "/") else { return false }
        return isName(String(suite.dropFirst(folder.count + 1)))
    }
    #endif

    struct FolderRefused: Error, CustomStringConvertible {
        let description: String
    }

    /// `<base>/VoiceHub-ThrowawayDefaults` (base with its links resolved),
    /// made with mode 0700 when missing. Refuses a link, anything but a
    /// folder, a folder of another user, or one others may open.
    static func ownFolder(in base: String) throws -> String {
        guard let resolved = realpath(base, nil) else { throw FolderRefused(description: "\(base) is missing") }
        let root = String(cString: resolved)
        free(resolved)
        let folder = (root as NSString).appendingPathComponent(folderName)
        if mkdir(folder, 0o700) != 0 && errno != EEXIST {
            throw FolderRefused(description: "\(folder) cannot be made (errno \(errno))")
        }
        // The folder itself, not what a link there points to.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: folder),
              let type = attributes[.type] as? FileAttributeType else {
            throw FolderRefused(description: "\(folder) cannot be read")
        }
        guard type != .typeSymbolicLink else { throw FolderRefused(description: "\(folder) is a link") }
        guard type == .typeDirectory else { throw FolderRefused(description: "\(folder) is not a folder") }
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == UInt32(getuid()) else {
            throw FolderRefused(description: "\(folder) is not this user's")
        }
        guard let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 == 0 else {
            throw FolderRefused(description: "\(folder) is open to others")
        }
        return folder
    }

    /// Removes the regular files in `folder` whose names have this helper's
    /// shape (`<label>.<UUID>.plist`) and that are older than `pruneAge`;
    /// nothing else, nothing below it. Returns the names it removed.
    @discardableResult
    static func prune(_ folder: String, now: Date) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return [] }
        var pruned: [String] = []
        for name in names.prefix(pruneLimit) where name.hasSuffix(".plist") && isName(String(name.dropLast(6))) {
            let path = (folder as NSString).appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > pruneAge else { continue }
            if removeRegularFile(path) { pruned.append(name) }
        }
        return pruned
    }

    /// A label: 1-128 of `A-Z a-z 0-9 . - _`, not starting with `.`.
    static func isLabel(_ label: String) -> Bool {
        guard (1...128).contains(label.utf8.count), !label.hasPrefix(".") else { return false }
        return label.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2E || byte == 0x2D || byte == 0x5F
        }
    }

    /// A suite name of this helper's shape, folder left out: `<label>.<UUID>`.
    static func isName(_ name: String) -> Bool {
        let uuidLength = 36
        guard name.utf8.count > uuidLength + 1 else { return false }
        let uuid = String(name.suffix(uuidLength))
        let label = String(name.dropLast(uuidLength + 1))
        guard name.dropLast(uuidLength).hasSuffix("."), let parsed = UUID(uuidString: uuid),
              parsed.uuidString == uuid else { return false }
        return isLabel(label)
    }

    /// Deletes `path` only if it is a regular file (never a link or folder).
    @discardableResult
    private static func removeRegularFile(_ path: String) -> Bool {
        guard let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType,
              type == .typeRegular else { return false }
        return (try? FileManager.default.removeItem(atPath: path)) != nil
    }
}
