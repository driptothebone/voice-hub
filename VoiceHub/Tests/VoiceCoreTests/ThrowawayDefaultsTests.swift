import Foundation
import XCTest
@testable import VoiceCore

/// #88: test runs left their throwaway preferences suites behind as real
/// files. The one helper every test and RenderCheck uses (`ThrowawayDefaults`)
/// leaves none, and on macOS never puts one in `~/Library/Preferences`.
final class ThrowawayDefaultsTests: XCTestCase {
    private func assertGone(_ suite: String, file: StaticString = #filePath, line: UInt = #line) {
        let path = ThrowawayDefaults.suiteFile(suite).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "suite file left behind: \(path)", file: file, line: line)
        #if !canImport(Darwin)
        // macOS: the helper never asks cfprefsd (that asking is what wrote
        // the file back, #88 round 2), so only the file is checked there.
        XCTAssertTrue((UserDefaults.standard.persistentDomain(forName: suite) ?? [:]).isEmpty, "values left behind",
                      file: file, line: line)
        #endif
        XCTAssertFalse(ThrowawayDefaults.unremoved.contains(suite), file: file, line: line)
        XCTAssertTrue(ThrowawayDefaults.isRemoved(suite), file: file, line: line)
    }

    /// Waits up to `seconds` for `path` to exist (cfprefsd may write late).
    private func waitForFile(_ path: String, seconds: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !FileManager.default.fileExists(atPath: path) {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    /// The suite's name without the macOS folder: `<label>.<UUID>`.
    private func name(of suite: String) -> String { (suite as NSString).lastPathComponent }

    func testASuiteThatWasWrittenAndSavedLeavesNoFileBehind() throws {
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests")
        // The label still says which test made it.
        XCTAssertTrue(name(of: suite).hasPrefix("VoiceHub.ThrowawayDefaultsTests."), suite)
        XCTAssertNotNil(UUID(uuidString: String(name(of: suite).dropFirst("VoiceHub.ThrowawayDefaultsTests.".count))))
        XCTAssertTrue(defaults is ThrowawayDefaults.Suite)
        defaults.set("standard", forKey: "visualTheme")
        defaults.set(Data("[]".utf8), forKey: "speech.servers")
        XCTAssertTrue(defaults.synchronize())
        XCTAssertTrue(waitForFile(ThrowawayDefaults.suiteFile(suite).path), "the suite is a real file before it is removed")
        XCTAssertTrue(ThrowawayDefaults.unremoved.contains(suite))
        XCTAssertFalse(ThrowawayDefaults.isRemoved(suite))
        ThrowawayDefaults.remove(suite)
        assertGone(suite)
    }

    func testASubclassMadeThroughTheHelperLeavesNoFileBehind() throws {
        final class Recording: ThrowawayDefaults.Suite {}
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.subclass") { Recording(suiteName: $0) }
        defaults.set(7, forKey: "count")
        XCTAssertTrue(defaults.synchronize())
        ThrowawayDefaults.remove(suite)
        assertGone(suite)
    }

    /// Round 3: on macOS every suite the helper hands out (make, make with a
    /// subclass, newSuite + open) is named by an absolute path in the
    /// helper's one folder, and its file appears there, at `<name>.plist`,
    /// after a synchronized write. On Linux the name is `<label>.<UUID>` and
    /// the file is in the XDG config folder.
    func testEverySuiteNameIsInTheHelpersFolderAndItsFileIsThere() throws {
        final class Recording: ThrowawayDefaults.Suite {}
        let plain = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.where")
        let subclass = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.where-subclass") { Recording(suiteName: $0) }
        let named = ThrowawayDefaults.newSuite("VoiceHub.ThrowawayDefaultsTests.where-opened")
        let opened = ThrowawayDefaults.open(named)
        let all: [(UserDefaults, String, String)] = [
            (plain.defaults, plain.suite, "VoiceHub.ThrowawayDefaultsTests.where"),
            (subclass.defaults, subclass.suite, "VoiceHub.ThrowawayDefaultsTests.where-subclass"),
            (opened, named, "VoiceHub.ThrowawayDefaultsTests.where-opened"),
        ]
        defer { all.forEach { ThrowawayDefaults.remove($0.1) } }
        #if canImport(Darwin)
        let folder = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }) + "/VoiceHub-ThrowawayDefaults"
        XCTAssertEqual(ThrowawayDefaults.folder, folder)
        let attributes = try FileManager.default.attributesOfItem(atPath: folder)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        #else
        let folder = ThrowawayDefaults.suiteFile("x").deletingLastPathComponent().path
        #endif
        for (defaults, suite, label) in all {
            #if canImport(Darwin)
            XCTAssertTrue(suite.hasPrefix("/"), "not an absolute path: \(suite)")
            XCTAssertEqual((suite as NSString).deletingLastPathComponent, folder, suite)
            XCTAssertTrue(ThrowawayDefaults.isInFolder(suite), suite)
            XCTAssertEqual(ThrowawayDefaults.suiteFile(suite).path, suite + ".plist")
            #else
            XCTAssertFalse(suite.contains("/"), suite)
            XCTAssertEqual(ThrowawayDefaults.suiteFile(suite).path, folder + "/" + suite + ".plist")
            #endif
            XCTAssertTrue(name(of: suite).hasPrefix(label + "."), suite)
            XCTAssertTrue(ThrowawayDefaults.isName(name(of: suite)), suite)
            defaults.set("here", forKey: "value")
            XCTAssertTrue(defaults.synchronize())
            XCTAssertEqual(ThrowawayDefaults.open(suite).string(forKey: "value"), "here")
            let file = ThrowawayDefaults.suiteFile(suite).path
            XCTAssertTrue(waitForFile(file), "no file at \(file) after a synchronized write")
            XCTAssertEqual((file as NSString).deletingLastPathComponent, folder)
        }
    }

    /// Round 2: a write after `remove` (an observer, a late background save,
    /// a view's storage) would make the platform write the file again. Every
    /// preferences object the helper made drops it, whatever setter it uses.
    func testAWriteAfterRemoveLeavesNoFileBehind() throws {
        let writes: [(String, (UserDefaults, String) -> Void)] = [
            ("object", { defaults, _ in defaults.set("after", forKey: "value") }),
            ("Int", { defaults, _ in defaults.set(1, forKey: "int") }),
            ("Float", { defaults, _ in defaults.set(Float(1), forKey: "float") }),
            ("Double", { defaults, _ in defaults.set(1.5, forKey: "double") }),
            ("Bool", { defaults, _ in defaults.set(true, forKey: "bool") }),
            ("URL", { defaults, _ in defaults.set(URL(fileURLWithPath: "/"), forKey: "url") }),
            ("removeObject", { defaults, _ in defaults.removeObject(forKey: "value") }),
            ("setPersistentDomain", { defaults, suite in defaults.setPersistentDomain(["value": "after"], forName: suite) }),
            ("removePersistentDomain", { defaults, suite in defaults.removePersistentDomain(forName: suite) }),
        ]
        // Each kind of write on its own suite, through the first object and
        // through a second one over the same suite (a relaunch).
        for (kind, write) in writes {
            for reopen in [false, true] {
                let (made, suite) = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.late")
                let defaults = reopen ? ThrowawayDefaults.open(suite) : made
                defaults.set("before", forKey: "value")
                XCTAssertTrue(defaults.synchronize())
                ThrowawayDefaults.remove(suite)
                write(defaults, suite)
                #if !canImport(Darwin)
                // swift-corelibs writes the file only here; macOS writes it by itself.
                _ = defaults.synchronize()
                #endif
                XCTAssertFalse(FileManager.default.fileExists(atPath: ThrowawayDefaults.suiteFile(suite).path),
                               "\(kind) after remove (reopened: \(reopen)) wrote the file again")
                assertGone(suite)
            }
        }
    }

    /// A late write to one suite never stops writes to another, live one.
    func testRemovingOneSuiteLeavesAnotherWritable() throws {
        let (gone, goneSuite) = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.gone")
        let (live, liveSuite) = ThrowawayDefaults.make("VoiceHub.ThrowawayDefaultsTests.live")
        defer { ThrowawayDefaults.remove(liveSuite) }
        ThrowawayDefaults.remove(goneSuite)
        gone.set("after", forKey: "value")
        live.set("live", forKey: "value")
        XCTAssertEqual(live.string(forKey: "value"), "live")
        XCTAssertFalse(ThrowawayDefaults.isRemoved(liveSuite))
        assertGone(goneSuite)
    }

    /// Never a file the helper did not make: another suite of the same
    /// shape (another run's leftover, a real preferences file) stays.
    func testANameTheHelperDidNotMakeIsNeverRemoved() throws {
        let label = "VoiceHub.ThrowawayDefaultsTests.kept"
        let (defaults, suite) = ThrowawayDefaults.make(label)
        defaults.set("kept", forKey: "value")
        XCTAssertTrue(defaults.synchronize())
        // The same shape in the same place, another UUID: not this helper's,
        // so nothing happens.
        let foreign = String(suite.dropLast(36)) + UUID().uuidString
        XCTAssertNotEqual(foreign, suite)
        XCTAssertFalse(ThrowawayDefaults.unremoved.contains(foreign))
        ThrowawayDefaults.remove(foreign)
        ThrowawayDefaults.remove("")
        ThrowawayDefaults.remove("../\(suite)")
        #if canImport(Darwin)
        // The same name without the folder (a plain-named suite in
        // ~/Library/Preferences) is not this helper's either.
        ThrowawayDefaults.remove(name(of: suite))
        #endif
        XCTAssertFalse(ThrowawayDefaults.isRemoved(foreign), "a name it did not make is not its to retire")
        XCTAssertEqual(defaults.string(forKey: "value"), "kept")
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?["value"] as? String, "kept")
        XCTAssertTrue(waitForFile(ThrowawayDefaults.suiteFile(suite).path))
        XCTAssertTrue(ThrowawayDefaults.unremoved.contains(suite))
        // Removing its own suite twice is harmless.
        ThrowawayDefaults.remove(suite)
        ThrowawayDefaults.remove(suite)
        assertGone(suite)
    }

    /// The file `remove` deletes is the platform's own place for the suite.
    func testTheSuiteFileIsWhereThePlatformKeepsIt() {
        let suite = ThrowawayDefaults.newSuite("VoiceHub.Example")
        defer { ThrowawayDefaults.remove(suite) }
        let path = ThrowawayDefaults.suiteFile(suite).path
        #if canImport(Darwin)
        // cfprefsd keeps a suite named by an absolute path at `<name>.plist`.
        XCTAssertEqual(path, suite + ".plist")
        XCTAssertFalse(path.contains("/Library/Preferences/"), path)
        #else
        XCTAssertTrue(path.hasSuffix("/\(suite).plist"), path)
        #endif
    }

    func testLabelsAndNamesHaveTheHelpersShape() {
        for label in ["VoiceHub.ThemeTests", "TicToolsThemeTests", "voicehub.fake-settings-backend", "server-speech-status",
                      "SpeechServerWriterTests.observed", "a_b"] {
            XCTAssertTrue(ThrowawayDefaults.isLabel(label), label)
            XCTAssertTrue(ThrowawayDefaults.isName("\(label).\(UUID().uuidString)"), label)
        }
        for label in ["", ".hidden", "a/b", "../x", "a b", "é", String(repeating: "a", count: 129)] {
            XCTAssertFalse(ThrowawayDefaults.isLabel(label), label)
        }
        let uuid = UUID().uuidString
        XCTAssertNotEqual(Self.lettered.lowercased(), Self.lettered, "the lowercase fixture must differ")
        XCTAssertTrue(ThrowawayDefaults.isName("VoiceHub.X.\(Self.lettered)"))
        for name in ["VoiceHub.X", "VoiceHub.X.\(Self.lettered.lowercased())", "VoiceHub.X-\(uuid)", ".\(uuid)", uuid,
                     "a/b.\(uuid)", "VoiceHub.X.\(uuid).plist", "VoiceHub.X.\(uuid)x"] {
            XCTAssertFalse(ThrowawayDefaults.isName(name), name)
        }
    }

    /// A fixed canonical UUID with A-F letters, so its lowercase form is
    /// never a valid name. A random UUID may be all digits; lowercasing it
    /// then changes nothing and the "invalid" fixture is valid (#111).
    private static let lettered = "6F1C2A9E-0B4D-4E8A-9C3B-ABCDEF012345"

    // MARK: The helper's folder (the macOS home of every suite)

    private func freshBase() throws -> String {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("vh88-base-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: base) }
        return base
    }

    func testTheFolderIsMadePrivateAndOnlyAPrivateFolderOfOursIsUsed() throws {
        let base = try freshBase()
        let folder = try ThrowawayDefaults.ownFolder(in: base)
        XCTAssertEqual((folder as NSString).lastPathComponent, "VoiceHub-ThrowawayDefaults")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try ThrowawayDefaults.ownFolder(in: base), folder, "the same folder on the next use")

        // Opened to others: refused, not repaired.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        XCTAssertThrowsError(try ThrowawayDefaults.ownFolder(in: base))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)

        // A link there (even to a private folder of ours) and a file are refused.
        for kind in ["link", "file"] {
            let other = try freshBase()
            let target = (other as NSString).appendingPathComponent("target")
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let place = (other as NSString).appendingPathComponent("VoiceHub-ThrowawayDefaults")
            if kind == "link" {
                try FileManager.default.createSymbolicLink(atPath: place, withDestinationPath: target)
            } else {
                XCTAssertTrue(FileManager.default.createFile(atPath: place, contents: Data()))
            }
            XCTAssertThrowsError(try ThrowawayDefaults.ownFolder(in: other), kind)
        }
    }

    func testPruneRemovesOnlyOldRegularFilesOfTheHelpersShape() throws {
        let folder = try ThrowawayDefaults.ownFolder(in: try freshBase())
        let manager = FileManager.default
        let old = Date().addingTimeInterval(-2 * 60 * 60)
        func path(_ name: String) -> String { (folder as NSString).appendingPathComponent(name) }
        func file(_ name: String, at date: Date) throws {
            XCTAssertTrue(manager.createFile(atPath: path(name), contents: Data("x".utf8)))
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: path(name))
        }
        let uuid = { UUID().uuidString }
        let stale = "VoiceHub.ThemeTests.\(uuid()).plist"
        try file(stale, at: old)
        let young = "VoiceHub.ThemeTests.\(uuid()).plist"
        try file(young, at: Date())
        // Old, but not this helper's shape (the lowercase one uses the
        // lettered UUID, so it always differs from a valid name).
        XCTAssertNotEqual(Self.lettered.lowercased(), Self.lettered, "the lowercase fixture must differ")
        XCTAssertTrue(ThrowawayDefaults.isName("VoiceHub.ThemeTests.\(Self.lettered)"))
        let others = ["notes.plist", "VoiceHub.ThemeTests.plist", "VoiceHub.ThemeTests.\(uuid()).plist.lock",
                      "VoiceHub.ThemeTests.\(Self.lettered.lowercased()).plist", "VoiceHub.ThemeTests.\(uuid())"]
        for name in others { try file(name, at: old) }
        // Old and of the helper's shape, but a link (its old target stays) and a folder.
        let outside = (try freshBase() as NSString).appendingPathComponent("target.plist")
        XCTAssertTrue(manager.createFile(atPath: outside, contents: Data("t".utf8)))
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: outside)
        let link = "VoiceHub.ThemeTests.\(uuid()).plist"
        try manager.createSymbolicLink(atPath: path(link), withDestinationPath: outside)
        let directory = "VoiceHub.ThemeTests.\(uuid()).plist"
        try manager.createDirectory(atPath: path(directory), withIntermediateDirectories: false)
        try file("\(directory)/VoiceHub.ThemeTests.\(uuid()).plist", at: old)
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: path(directory))

        XCTAssertEqual(ThrowawayDefaults.prune(folder, now: Date()), [stale])
        XCTAssertFalse(manager.fileExists(atPath: path(stale)))
        for name in [young, link, directory] + others {
            XCTAssertNotNil(try? manager.attributesOfItem(atPath: path(name)), "\(name) was removed")
        }
        XCTAssertTrue(manager.fileExists(atPath: outside), "a link's target is never touched")
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: path(directory)).count, 1, "nothing below the folder")
        XCTAssertEqual(ThrowawayDefaults.prune(folder, now: Date()), [], "a second prune finds nothing")
        XCTAssertEqual(ThrowawayDefaults.prune(path("missing"), now: Date()), [])
    }

    // MARK: Nothing comes back after the process ends

    /// The real user's home from the user database: on macOS
    /// `NSHomeDirectory()` follows `CFFIXED_USER_HOME`, cfprefsd does not.
    private static func realHome() throws -> String {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let home: String? = buffer.withUnsafeMutableBufferPointer { bytes in
            guard let base = bytes.baseAddress, getpwuid_r(getuid(), &entry, base, bytes.count, &result) == 0, result != nil,
                  let directory = entry.pw_dir else { return nil }
            return String(cString: directory)
        }
        guard let home, home.hasPrefix("/") else { throw XCTSkip("no home folder for this user") }
        return home
    }

    /// Where the platform would put a suite with a plain name: the real
    /// `~/Library/Preferences` on macOS, the XDG config folder on Linux.
    private static func platformPreferencesFolder() throws -> String {
        #if canImport(Darwin)
        return try realHome() + "/Library/Preferences"
        #else
        return ThrowawayDefaults.suiteFile("x").deletingLastPathComponent().path
        #endif
    }

    /// Round 3, the measured macOS race: a suite file deleted from
    /// `~/Library/Preferences` came back up to ~15 s after `synchronize()`,
    /// often after the process ended. A child process makes 16 suites under
    /// a run tag of its own, writes and synchronizes each, removes them all
    /// through the helper (4 get one more write after their remove) and
    /// exits. For 20 s after it ended, the parent watches the platform's
    /// preferences folder (on macOS the real `~/Library/Preferences`, home
    /// from the user database) for any file with that run tag: there must
    /// be none. A failing run deletes exactly the regular files it reported.
    func testNoSuiteFileComesBackAfterRemoveOrAfterTheProcessEnds() throws {
        let marker = "VOICEHUB_THROWAWAY_RACE_CHILD"
        if let child = ProcessInfo.processInfo.environment[marker] {
            let parts = child.split(separator: "|", maxSplits: 1).map(String.init)
            return try raceChild(tag: parts[0], list: parts[1])
        }
        let preferences = try Self.platformPreferencesFolder()
        let tag = "run" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vh88-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let list = folder.appendingPathComponent("suites.txt")
        defer {
            try? FileManager.default.removeItem(at: list)
            try? FileManager.default.removeItem(at: folder)
        }
        let child = Process()
        let filter = "\(String(reflecting: type(of: self)))/\(#function.prefix { $0 != "(" })"
        #if os(macOS)
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", filter, Bundle(for: type(of: self)).bundleURL.path]
        #else
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [filter]
        #endif
        var environment = ProcessInfo.processInfo.environment
        environment[marker] = "\(tag)|\(list.path)"
        environment["SDKROOT"] = "macosx"
        child.environment = environment
        try child.run()
        let deadline = Date().addingTimeInterval(60)
        while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            XCTFail("the race child did not finish in 60 s")
        }
        XCTAssertEqual(child.terminationStatus, 0, "the race child failed (see its output)")
        // Watch for 20 s after the child ended (cfprefsd's delay was up to ~15 s).
        var seen = Set<String>()
        let watchEnd = Date().addingTimeInterval(20)
        repeat {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: preferences)) ?? []
            seen.formUnion(names.filter { $0.contains(tag) })
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < watchEnd
        seen.formUnion(((try? FileManager.default.contentsOfDirectory(atPath: preferences)) ?? []).filter { $0.contains(tag) })
        let suites = ((try? String(contentsOf: list, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(suites.count, 16, "the child named every suite it made")
        XCTAssertEqual(seen.sorted(), [], "suite files in \(preferences) within 20 s after the child's remove and exit")
        // A failing run leaves nothing either: only the regular files it
        // reported (names with this run's tag), in that one folder.
        for name in seen {
            let path = (preferences as NSString).appendingPathComponent(name)
            if (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private func raceChild(tag: String, list: String) throws {
        var race: [(UserDefaults, String)] = []
        var late: [(UserDefaults, String)] = []
        for index in 0..<16 {
            let made = ThrowawayDefaults.make(index < 12 ? "VoiceHub.ThrowawayDefaultsTests.race-\(tag)"
                                                         : "VoiceHub.ThrowawayDefaultsTests.race-late-\(tag)")
            made.defaults.set("value \(index)", forKey: "value")
            XCTAssertTrue(made.defaults.synchronize())
            if index < 12 { race.append(made) } else { late.append(made) }
        }
        let suites = (race + late).map(\.1)
        // Named before anything is removed, so the parent knows every one.
        try suites.joined(separator: "\n").write(toFile: list, atomically: true, encoding: .utf8)
        suites.forEach(ThrowawayDefaults.remove)
        for (defaults, _) in late {
            defaults.set("after", forKey: "value")
            #if !canImport(Darwin)
            _ = defaults.synchronize()
            #endif
        }
    }
}
