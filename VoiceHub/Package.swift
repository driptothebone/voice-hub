// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VoiceHub",
    platforms: [.macOS(.v14)],
    products: [
        // Exposed for the source app, render target, and tests.
        .library(name: "VoiceCore", targets: ["VoiceCore"]),
        .executable(name: "voice-hub", targets: ["VoiceHubCommand"]),
    ],
    targets: [
        // Shared logic + views + the Voice app delegate. Only VoiceAppDelegate
        // is public; everything else stays internal to the module.
        // The local control channel's wire protocol and Unix socket, shared by
        // the app and the voice-hub command. Foundation only.
        .target(name: "VoiceHubControl", path: "Sources/VoiceHubControl"),
        // Maintained shared tic-tools kit. Apps vendor independent copies;
        // see docs/THEME-KIT.md for tests, versioning and drift checks.
        .target(
            name: "TicToolsTheme",
            path: "Sources/TicToolsTheme",
            resources: [
                .copy("Resources/PressStart2P-Regular.ttf"),
                .copy("Resources/PressStart2P-OFL.txt"),
            ]
        ),
        // VoiceCore: the one throwaway-preferences helper (`ThrowawayDefaults`, #88).
        .testTarget(name: "TicToolsThemeTests", dependencies: ["TicToolsTheme", "VoiceCore"],
                    path: "Tests/TicToolsThemeTests"),
        .target(
            name: "VoiceCore",
            dependencies: ["VoiceHubControl", "TicToolsTheme"],
            path: "Sources/VoiceCore"
        ),
        // The Voice app: TTS + STT + model selection + dictation hotkey.
        .executableTarget(
            name: "VoiceApp",
            dependencies: ["VoiceCore"],
            path: "Sources/VoiceApp"
        ),
        // Dev-only: runs the scenario tests' isolated app-state scenarios.
        .executableTarget(
            name: "VoiceHubScenarios",
            dependencies: ["VoiceCore"],
            path: "Sources/VoiceHubScenarios"
        ),
        // Dev-only: headless render of VoicePopover to PNG for layout checks.
        .executableTarget(
            name: "RenderCheck",
            dependencies: ["VoiceCore"],
            path: "Sources/RenderCheck"
        ),
        .target(name: "VoiceHubCLI", dependencies: ["VoiceHubControl"], path: "Sources/VoiceHubCLI"),
        .executableTarget(name: "VoiceHubCommand", dependencies: ["VoiceHubCLI"],
                          path: "Sources/VoiceHubCommand"),
        .testTarget(name: "VoiceHubCLITests", dependencies: ["VoiceHubCLI", "VoiceHubControl"],
                    path: "Tests/VoiceHubCLITests"),
        .testTarget(name: "VoiceHubControlTests", dependencies: ["VoiceHubControl"],
                    path: "Tests/VoiceHubControlTests"),
        // Voice catalog + strict resolver coverage. These are pure-logic tests
        // (no UI, no audio) — the live synthesis check is scripts/verify-voices.sh.
        .testTarget(
            name: "VoiceCoreTests",
            dependencies: ["VoiceCore", "VoiceHubControl", "TicToolsTheme"],
            path: "Tests/VoiceCoreTests"
        ),
    ]
)

#if os(Linux)
// Linux port (branch `linux`). The macOS package above is unchanged; this
// block only rewrites it when building on Linux:
// - targets that need Apple-only frameworks (SwiftUI, AppKit, Carbon,
//   AVFoundation, CoreAudio, WidgetKit) are left out;
// - VoiceCore is built from its Foundation-only files (the same files the
//   macOS app compiles, plus Sources/VoiceCore/Linux/, which is empty on macOS),
//   with swift-crypto for CryptoKit and PosixNetwork for Network.framework;
// - voice-hub-server is the headless speech server.
let appleOnlyTargets: Set<String> = [
    "TicToolsTheme", "TicToolsThemeTests", "VoiceApp", "VoiceHubScenarios", "RenderCheck",
]
package.targets.removeAll { appleOnlyTargets.contains($0.name) }
package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0"))

let linuxVoiceCoreSources = [
    "APIAuthorizer.swift", "APIKeyStore.swift", "AppBundleInfo.swift", "AppControlRouter.swift",
    "AppControlService.swift", "ControlCommands+Core.swift", "ControlCommands+Keys.swift",
    "ControlCommands+Models.swift", "ControlCommands+Settings.swift", "DeliveryGuard.swift", "DoctorIssues.swift", "DictationJobState.swift", "Diagnostics.swift", "EngineModels.swift", "JobQueue.swift",
    "KokoroVoiceCatalog.swift", "Localized.swift", "ModelAssets.swift", "ModelCatalog.swift", "ModelInstaller.swift",
    "ModelState.swift", "NetworkServerState.swift", "OpenAIAudio.swift", "PairingWindow.swift", "PiperVoices.swift", "ServerPairingLink.swift", "DevicePairing.swift", "ServerDiscovery.swift",
    "ServerAccessLog.swift", "ServerAuthTypes.swift", "ServerBindScope.swift", "ServerIdentity.swift", "ServerAddressSet.swift",
    "ServerPathRules.swift", "ServerRoutingBudget.swift", "SettingsRegistry.swift", "CommandLineToolSettings.swift",
    "SpecialKeyMapping.swift",
    "SpeechEngines.swift", "TailscaleDNSName.swift", "ThrowawayDefaults.swift",
    "TTSSpeed.swift", "TranscriptHistory.swift", "TranscriptOrigin.swift", "UpdateCheck.swift", "VoiceAppState+API.swift",
    "VoiceAppState+Models.swift", "VoiceAppState+Network.swift", "VoiceAppState+ServerInfo.swift",
    "VoiceModelsServer.swift", "Linux",
]
// VoiceCoreTests that exercise the portable code above.
let linuxVoiceCoreTests = [
    "APIAuthorizerTests.swift", "APIKeyStoreTests.swift", "ContractTests.swift",
    "JobQueueSnapshotTests.swift", "KokoroVoiceCatalogTests.swift", "OpenAIAudioTests.swift",
    "ServerAccessTests.swift", "ServerListenerIntegrationTests.swift",
    "DeliveryGuardTests.swift", "DiagnosticsPrivacyTests.swift",
    "LosslessTTSTests.swift",
    "ModelAssetInstallerTests.swift", "ModelAssetRemovalTests.swift", "PiperVoiceTests.swift",
    "SecurityBoundaryTests.swift", "TranscriptHistoryTests.swift", "UpdateCheckTests.swift",
    "ControlCoreCommandTests.swift", "FixturePathIsolation.swift", "FixturePathIsolationTests.swift",
    "OldServerFixture.swift", "ServerInfoTests.swift", "ServerAddressSetTests.swift", "ServerPathRulesTests.swift",
    "PairingWindowTests.swift", "ServerPairingLinkTests.swift", "CommandLineToolSettingsTests.swift", "DevicePairingTests.swift", "ServerDiscoveryTests.swift", "ThrowawayDefaultsTests.swift", "SpecialKeyMappingTests.swift", "Linux",
]
let crypto: Target.Dependency = .product(name: "Crypto", package: "swift-crypto")
for target in package.targets {
    switch target.name {
    case "VoiceCore":
        target.dependencies = ["VoiceHubControl", "PosixNetwork", crypto]
        target.sources = linuxVoiceCoreSources
    case "VoiceCoreTests":
        // VoiceCoreTestIsolation gives the test runner a temporary data folder
        // before `main`, so `swift test` never touches ~/.local/share/voicehub.
        target.dependencies = ["VoiceCore", "VoiceHubControl", "PosixNetwork", "VoiceCoreTestIsolation", crypto]
        target.sources = linuxVoiceCoreTests
    default:
        break
    }
}
package.targets += [
    .target(name: "PosixNetwork", path: "Sources/PosixNetwork"),
    .target(name: "VoiceCoreTestIsolation", path: "Tests/VoiceCoreTestIsolation"),
    .executableTarget(name: "VoiceHubServer", dependencies: ["VoiceCore"], path: "Sources/VoiceHubServer"),
]
package.products += [.executable(name: "voice-hub-server", targets: ["VoiceHubServer"])]
#endif
