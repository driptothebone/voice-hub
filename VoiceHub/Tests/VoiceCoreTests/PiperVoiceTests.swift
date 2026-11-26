import XCTest
@testable import VoiceCore

/// Piper voices are listed by name and language, not as raw file ids (round 4).
final class PiperVoiceTests: XCTestCase {
    func testParsesTheShippedVoice() {
        let voice = PiperVoice(id: "en_US-ljspeech-high")
        XCTAssertEqual(voice.name, "LJSpeech")
        XCTAssertEqual(voice.quality, "high")
        XCTAssertEqual(voice.displayName, "LJSpeech (high)")
        XCTAssertEqual(voice.locale, "en-US")
        XCTAssertEqual(voice.group(language: "en"), "English (United States)")
        XCTAssertEqual(voice.group(language: "fr"), "anglais (États-Unis)")
        XCTAssertEqual(voice.id, "en_US-ljspeech-high", "the id stays the selection and synth argument")
    }

    func testOtherShapesOfName() {
        XCTAssertEqual(PiperVoice(id: "fr_FR-siwis-medium").displayName, "Siwis (medium)")
        XCTAssertEqual(PiperVoice(id: "en_GB-alba-x_low").displayName, "Alba (x low)")
        XCTAssertEqual(PiperVoice(id: "de_DE-thorsten").displayName, "Thorsten")
        let odd = PiperVoice(id: "custom")
        XCTAssertEqual(odd.displayName, "custom")
        XCTAssertEqual(odd.group(language: "en"), "Other")
    }

    func testGroupsAreByLanguageAndSorted() {
        let groups = PiperVoice.groups(["fr_FR-siwis-medium", "en_US-ryan-high", "en_US-amy-low"], language: "en")
        XCTAssertEqual(groups.map(\.name), ["English (United States)", "French (France)"])
        XCTAssertEqual(groups[0].voices.map(\.displayName), ["Amy (low)", "Ryan (high)"])
    }
}

/// Piper runs as `python -m piper`; a venv whose interpreter is gone (copied
/// from another Mac) must read as unavailable, not as a silent option.
final class PiperLauncherTests: XCTestCase {
    func testPrefersBundledPythonThenVenvAndRejectsADanglingInterpreter() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("piper-launcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = dir.appendingPathComponent("runtime/bin")
        let module = dir.appendingPathComponent("runtime/lib/python3.13/site-packages/piper")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try Data().write(to: module.appendingPathComponent("__main__.py"))
        let working = bin.appendingPathComponent("python3").path
        FileManager.default.createFile(atPath: working, contents: Data("#!/bin/sh\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        // An interpreter without the piper module is not a Piper runtime.
        let bare = dir.appendingPathComponent("bare/bin")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        let noModule = bare.appendingPathComponent("python3").path
        FileManager.default.createFile(atPath: noModule, contents: Data("#!/bin/sh\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        let dangling = dir.appendingPathComponent("dead-python3").path
        try FileManager.default.createSymbolicLink(atPath: dangling, withDestinationPath: "/nonexistent/python3.14")

        XCTAssertEqual(Services.piperPython(bundled: working, venv: dangling), working)
        XCTAssertEqual(Services.piperPython(bundled: nil, venv: working), working)
        XCTAssertEqual(Services.piperPython(bundled: dangling, venv: working), working)
        XCTAssertNil(Services.piperPython(bundled: nil, venv: dangling), "a venv whose interpreter is gone")
        XCTAssertNil(Services.piperPython(bundled: noModule, venv: dangling), "runtime missing, not callable")
        XCTAssertEqual(Services.piperPython(bundled: noModule, venv: working), working)
    }
}
