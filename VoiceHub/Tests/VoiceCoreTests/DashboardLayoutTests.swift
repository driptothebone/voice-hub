import AppKit
import SwiftUI
import TicToolsTheme
import XCTest
@testable import VoiceCore

final class DashboardLayoutTests: XCTestCase {
    func testSuiteWindowAndSidebarDimensions() {
        XCTAssertEqual(DashboardLayout.defaultSize, CGSize(width: 520, height: 500))
        XCTAssertEqual(DashboardLayout.minimumSize, CGSize(width: 520, height: 400))
        XCTAssertEqual(DashboardLayout.sidebarWidth, 166)
    }

    func testDisplayFirstDirectoryPreservesEverySettingsPage() {
        XCTAssertEqual(VoiceSettingsPage.allCases.map(\.rawValue),
                       ["display", "textToSpeech", "speechToText", "models", "localAPI", "agents", "about"])
        XCTAssertEqual(VoiceSettingsPage.speechToText.macros, [.toggleDictation])
        XCTAssertEqual(VoiceSettingsPage.textToSpeech.macros, [.readSelection, .pauseResume, .stopSpeech])
    }

    func testCRTControlsHaveOpaqueAppOwnedBacking() {
        XCTAssertEqual(VoiceControlStyle.retroBackground.resolve(in: EnvironmentValues()).opacity, 1)
    }

    /// Owner 2026-10-09: the suite's wide rectangle gear, never the square one.
    func testGearIsTheSuiteWideRectangleInBothThemesAndStates() {
        let measure = {
            for theme in [VisualTheme.standard, .retro] {
                for selected in [false, true] {
                    let host = NSHostingView(rootView: TicToolsSettingsButton(selected: selected, help: "Settings", action: {})
                        .themeRoot(brand: .app, theme: theme, allowsSweep: false))
                    let size = host.fittingSize
                    XCTAssertGreaterThan(size.width, size.height + 2, "\(theme), selected=\(selected): \(size)")
                }
            }
        }
        if Thread.isMainThread { measure() } else { DispatchQueue.main.sync(execute: measure) }
    }

    /// Integration guard: main's complete model controls must remain reachable
    /// from the suite directory, not stranded in the old one-page Settings.
    func testModelsPageIncludesEveryManagedModelAndManagementAction() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore/SettingsSection.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        // The models page may lead with the speech servers row, but `case .models:`
        // must still render `modelsSection` as its next statement.
        let modelsCase = #"case \.models:\n(?:\s*SpeechServersSection\(model: speechServers\)\n)?\s*modelsSection\n"#
        XCTAssertNotNil(text.range(of: modelsCase, options: .regularExpression),
                        "case .models: must render modelsSection (optionally after the speech servers row)")
        for model in ManagedModel.all {
            XCTAssertTrue(text.contains("modelRow(.\(model.id == "large-v3" ? "largeV3" : model.id == "large-v3-turbo" ? "largeV3Turbo" : model.id),"), model.id)
        }
        for action in ["downloadModel", "verifyModel", "repairModel", "removeModel", "cancelModelTask"] {
            XCTAssertTrue(text.contains("appState.\(action)("), action)
        }
    }
}
