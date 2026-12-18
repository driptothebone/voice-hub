import SwiftUI
@_spi(Rendering) import TicToolsTheme
import VoiceHubControl

/// Desktop-only Settings directory, opened by either surface's gear.
/// Reference-width sidebar and independently scrolling grouped content keep
/// every setting reachable at the shared default/minimum window sizes.
///
/// Slow reads (folder size, access-log count, audio devices) come from
/// `SettingsPaneModel`, off the main thread, so opening the pane never waits
/// on the disk.
struct SettingsSection: View {
    @EnvironmentObject var appState: VoiceAppState
    @ObservedObject var pane: SettingsPaneModel
    @State private var checkingForUpdates = false
    @State private var updateOutcome: UpdateCheck.Outcome?
    @AppStorage(VisualTheme.defaultsKey) private var visualTheme: VisualTheme = VisualTheme.defaultTheme
    @AppStorage(MenuBarIconStyle.colouredDefaultsKey) private var colouredMenuBarIcon = true
    @AppStorage(ThemePreferences.sweepDefaultsKey) private var sweepEnabled = ThemePreferences.sweepDefault
    @AppStorage(AccentChoice.defaultsKey) private var accentRaw = AccentChoice.defaultChoice.rawValue
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.ticToolsReduceMotionOverride) private var reduceMotionOverride
    @State private var confirmClearHistory = false
    @State private var storageError: String?
    @State private var modelPendingRemoval: String?
    @State private var commandLineInstallMessage: String?
    @State private var commandLineTool = CommandLineToolSettings.current()
    /// Settings > Models > Speech engine (speech servers, #54). Lives as long as Settings.
    @StateObject private var speechServers = SpeechServersModel()
    /// The one Retro menu open in the pane (by title). A Retro menu's panel
    /// draws below its row as an overlay, so the row and the group holding it
    /// are raised above the rows and groups after them while it is open.
    @State private var openMenu: String?
    /// RenderCheck only: shows the pane scrolled down by this many points (a
    /// window-less render cannot scroll the SwiftUI scroll view itself).
    @Environment(\.settingsRenderScrollOffset) private var renderScrollOffset

    var previewVersion: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                directory.frame(width: DashboardLayout.sidebarWidth)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(LocalizedStringKey(appState.settingsPage.title))
                            .themedText(.heading)
                            .accessibilityAddTraits(.isHeader)
                        selectedPage
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .offset(y: -renderScrollOffset)
                }
                .scrollIndicators(.visible)
                .id(appState.settingsPage)
            }
            Divider()
            Text("Version \(previewVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? UpdateCheck.currentVersion))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .onChange(of: appState.settingsPage) { _, _ in
            openMenu = nil
            appState.endMacroCapture()
            appState.freshAPIKeySecret = nil
        }
        .onAppear { pane.open(); takePairingLink() }
        .onChange(of: appState.pendingPairingLink) { _, _ in takePairingLink() }
        .onDisappear { pane.close(); appState.endMacroCapture(); appState.freshAPIKeySecret = nil; openMenu = nil }
        .onChange(of: appState.recentTranscripts) { _, _ in pane.refreshStorage() }
        .alert("Clear history?", isPresented: $confirmClearHistory) {
            Button("Clear history", role: .destructive) {
                do { try appState.clearTranscriptHistory(); pane.refreshStorage() }
                catch { storageError = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This removes recent transcripts only. Recordings and models are kept.")
        }
        .alert("Could not clear history", isPresented: Binding(
            get: { storageError != nil }, set: { if !$0 { storageError = nil } })) {
            Button("OK") { storageError = nil }
        } message: {
            Text(storageError ?? "")
        }
        .onChange(of: appState.ttsEngine) { _, _ in
            if !appState.availableVoices.contains(where: { $0.name == appState.ttsVoice }) {
                appState.ttsVoice = appState.availableVoices.first?.name ?? ""
            }
        }
        .onChange(of: appState.ttsVoice) { _, newValue in
            appState.setVoice(newValue)
        }
        .onChange(of: appState.sttModel) { _, newValue in
            appState.setSTTModel(newValue)
        }
        .onChange(of: appState.sttLanguage) { _, newValue in
            appState.setSTTLanguage(newValue)
        }
    }

    /// A `voicehub://pair` link the app was opened with (#96): fills in
    /// Settings → Models → Add a server, once. Nothing is sent from here.
    private func takePairingLink() {
        guard let url = appState.pendingPairingLink else { return }
        appState.pendingPairingLink = nil
        appState.settingsPage = .models
        speechServers.openLink(url)
    }

    private var directory: some View {
        VStack(spacing: 2) {
            ForEach(VoiceSettingsPage.allCases) { page in
                Button { appState.settingsPage = page } label: {
                    SettingsDirectoryRow(page: page, selected: appState.settingsPage == page)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(appState.settingsPage == page ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var selectedPage: some View {
        switch appState.settingsPage {
        case .display:
            appearanceSection.zIndex(raised([L("Theme"), L("Accent colour")]))
            interfaceSection.zIndex(raised([L("App language")]))
        case .speechToText:
            speechToTextSection.zIndex(raised([L("Model"), L("Dictation language")]))
            microphoneSection.zIndex(raised([L("Microphone")]))
            macrosSection(appState.settingsPage.macros).zIndex(raised([L("Special key")]))
            storageSection
        case .textToSpeech:
            textToSpeechSection.zIndex(raised([L("Engine")]))
            speakerSection.zIndex(raised([L("Speaker")]))
            macrosSection(appState.settingsPage.macros).zIndex(raised([L("Special key")]))
        case .models:
            SpeechServersSection(model: speechServers)
            modelsSection
        case .localAPI:
            serverSection.zIndex(raised([L("Expires")]))
        case .agents:
            SettingsGroup("Command-line tool") {
                Text("Use voice-hub --help for commands and --json for machine-readable output.")
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 7)
                commandLineToolSection
            }
        case .about:
            SettingsGroup("Voice Hub") {
                Text("Local dictation and read-aloud, powered by Whisper and Kokoro.")
                    .themedText(.label)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 7)
            }
            updatesSection
        }
    }

    /// 1 for the group whose Retro menu is open, else 0.
    private func raised(_ titles: [String]) -> Double {
        openMenu.map(titles.contains) == true ? 1 : 0
    }

    /// A row holding a Retro menu: raised above the rows after it while open.
    private func menuRow<Value: Hashable>(_ title: String, label: LocalizedStringKey, selection: Binding<Value>,
                                          options: [(value: Value, label: String)]) -> some View {
        SettingsRow(label) {
            ThemedMenuPicker(title, selection: selection, options: options, openMenu: $openMenu)
        }
        .zIndex(openMenu == title ? 1 : 0)
    }

    // MARK: - Display

    /// The released kit's preference policy, with app-local EN/FR strings.
    /// The vendored kit deliberately remains byte-for-byte unchanged.
    private var appearanceSection: some View {
        SettingsGroup("Appearance") {
            SettingsRow("Theme", detail: Text(verbatim: L(visualTheme.detail))) {
                ThemedMenuPicker(L("Theme"), selection: $visualTheme,
                                 options: VisualTheme.allCases.map { ($0, L($0.title)) }, openMenu: $openMenu)
            }.zIndex(openMenu == L("Theme") ? 1 : 0)
            SettingsRow("Accent colour", detail: Text(verbatim: accentDetail)) {
                ThemedMenuPicker(L("Accent colour"), selection: Binding(
                    get: { AppearanceSettingsSection<EmptyView>.accentPickerShows(stored: accentRaw, theme: visualTheme) },
                    set: { accentRaw = $0.rawValue }),
                    options: AccentChoice.allCases.map { ($0, L($0.title)) }, openMenu: $openMenu)
            }
            .disabled(visualTheme.isRetro)
            .zIndex(openMenu == L("Accent colour") ? 1 : 0)
            SettingsToggleRow("CRT refresh sweep", detail: Text(verbatim: sweepDetail), isOn: Binding(
                get: { AppearanceSettingsSection<EmptyView>.sweepSwitchShowsOn(
                    stored: sweepEnabled, theme: visualTheme, reduceMotion: reduceMotion) },
                set: { sweepEnabled = $0 }))
                .disabled(!AppearanceSettingsSection<EmptyView>.sweepSwitchEnabled(
                    theme: visualTheme, reduceMotion: reduceMotion))
            SettingsToggleRow("Colour menu-bar icon", isOn: $colouredMenuBarIcon)
                .disabled(visualTheme != .retro)
        }
    }

    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    private var accentDetail: String {
        if visualTheme.isRetro { return L("Retro CRT always uses Voice Hub's colour.") }
        return AccentChoice(storedValue: accentRaw) == .app
            ? L("Switches, buttons and pickers use Voice Hub's colour.")
            : L("Follows the accent colour in System Settings › Appearance.")
    }
    private var sweepDetail: String {
        if reduceMotion { return L("Off while Reduce Motion is on in System Settings › Accessibility › Display.") }
        return visualTheme.isRetro
            ? L("A slow scan band drifts down the window, like an old CRT refreshing.")
            : L("Only in the Retro CRT theme.")
    }

    // MARK: - Models

    /// This Mac's own models. With the speech servers chosen they are the automatic backup.
    private var modelsSection: some View {
        SettingsGroup(speechServers.location == .servers ? LocalizedStringKey("This Mac (backup)") : LocalizedStringKey("This Mac")) {
            SettingsToggleRow(Text(verbatim: "Whisper"),    // engine names are not translated
                              detail: Text(appState.whisperModelInstalled
                                           ? LocalizedStringKey("Speech to text")
                                           : LocalizedStringKey("Speech to text · model not downloaded")),
                              isOn: Binding(get: { appState.whisperDesired },
                                            set: { appState.setModelEnabled(whisper: $0) }))
                .disabled(!appState.whisperModelInstalled)

            SettingsToggleRow(Text(verbatim: "Kokoro"),
                              detail: Text(appState.settingsKokoroInstalled
                                           ? LocalizedStringKey("Text to speech")
                                           : LocalizedStringKey("Text to speech · model not downloaded")),
                              isOn: Binding(get: { appState.kokoroLoaded },
                                            set: { appState.setModelEnabled(kokoro: $0) }))
                .disabled(!appState.settingsKokoroInstalled)

            SettingsToggleRow(Text(verbatim: "Piper"),
                              detail: Text(appState.piperAvailable
                                           ? LocalizedStringKey("Text to speech")
                                           : LocalizedStringKey("Text to speech · download the voice first")),
                              isOn: Binding(get: { appState.piperLoaded },
                                            set: { appState.setModelEnabled(piper: $0) }))
                .disabled(!appState.piperAvailable)

            // Every model is a download; none ships inside the app.
            modelRow(.largeV3, title: "Whisper large-v3 model", download: "Download 3.1 GB")
            modelRow(.kokoro, title: "Kokoro read-aloud model", download: "Download 354 MB")
            modelRow(.largeV3Turbo, title: "Whisper large-v3-turbo model (optional)", download: "Download 1.6 GB")
            modelRow(.base, title: "Whisper base model (optional)", download: "Download 148 MB")
            modelRow(.small, title: "Whisper small model (optional)", download: "Download 488 MB")
            modelRow(.medium, title: "Whisper medium model (optional)", download: "Download 1.5 GB")
            modelRow(.piper, title: "Piper LJ Speech voice (optional)", download: "Download 114 MB")
        } footer: {
            Text("Downloads never change the selected model or engine. Large-v3 stays the default. Piper's engine is built in; only its voice is downloaded.")
        }
        .alert("Delete model?", isPresented: Binding(
            get: { modelPendingRemoval != nil }, set: { if !$0 { modelPendingRemoval = nil } })) {
            Button("Delete", role: .destructive) {
                if let id = modelPendingRemoval {
                    if case .failure(let error) = appState.removeModel(id) {
                        appState.modelMessages[id] = error.message
                    }
                }
                modelPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { modelPendingRemoval = nil }
        } message: {
            Text("This deletes the downloaded model files. The selection is kept; you can download them again.")
        }
    }

    /// One downloadable model: Download, or Verify + Repair once installed;
    /// progress (with Cancel) while it downloads or is checked. One model task
    /// runs at a time, so the other rows wait.
    private func modelRow(_ model: ManagedModel, title: LocalizedStringKey,
                          download: LocalizedStringKey) -> some View {
        let message = appState.modelMessages[model.id].flatMap { $0.isEmpty ? nil : $0 }
        return SettingsRow(title, detail: message.map { Text(verbatim: $0) }) {
            if let task = appState.modelTask, task.model == model.id {
                HStack(spacing: 8) {
                    ThemedMeter(value: task.fraction)
                        .frame(width: 140)
                        .accessibilityValue(Text(task.fraction.formatted(.percent.precision(.fractionLength(0)))))
                    Text(task.fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button { appState.cancelModelTask() } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.voiceControl)
                    .controlSize(.small)
                    .help("Cancel")
                }
            } else if model.assets.contains(where: { ModelFileRemoval.present(ModelAssets.path(of: $0)) }) {
                HStack(spacing: 8) {
                    Button("Verify") { appState.verifyModel(model.id) }
                    Button("Repair") { appState.repairModel(model.id) }
                    Button("Delete", role: .destructive) { modelPendingRemoval = model.id }
                        .disabled(!appState.modelInventory.removable(model.assets.map { ModelAssets.path(of: $0) }))
                }
                .buttonStyle(.voiceControl)
                .disabled(appState.modelTask != nil)
            } else if model.isDefault {
                Button(download) { appState.downloadModel(model.id) }
                    .buttonStyle(.voiceControlProminent)
                    .disabled(appState.modelTask != nil)
            } else {
                // Optional models never compete with the default for attention.
                Button(download) { appState.downloadModel(model.id) }
                    .buttonStyle(.voiceControl)
                    .disabled(appState.modelTask != nil)
            }
        }
    }

    // MARK: - Text to Speech

    private var textToSpeechSection: some View {
        SettingsGroup("Text to Speech") {
            // A one-option picker is noise; show the engine choice only when
            // there is actually more than one engine installed.
            if appState.availableTTSEngines.count > 1 {
                menuRow(L("Engine"), label: "Engine", selection: $appState.ttsEngine,
                        options: appState.availableTTSEngines.map { ($0, $0.rawValue) })
            }

            SettingsRow("Voice") {
                HStack(spacing: 8) {
                    // Kokoro groups by accent (there are 28 English voices — a
                    // flat list is unreadable). Piper: same grouping by
                    // language, readable names; the tag stays the voice id the
                    // synth needs.
                    GroupedMenuPicker(title: L("Voice"), selection: $appState.ttsVoice, groups: voiceGroups)

                    // Audition: speak one fixed sentence in the selected voice so a
                    // choice can be heard before it is committed.
                    Button {
                        appState.auditionVoice()
                    } label: {
                        Image(systemName: appState.auditioning ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.voiceControl)
                    .help("Preview this voice")
                    .disabled(!appState.canAuditionVoice)
                }
            }

            // Read-aloud speed for the app's own Speak paths; the local API
            // keeps normal speed. Snapped to 0.05 in the binding.
            SettingsRow("Speed") {
                HStack(spacing: 8) {
                    ThemedSlider(L("Speed"),
                                 value: Binding(get: { appState.ttsSpeed },
                                                set: { appState.ttsSpeed = TTSSpeed.snapped($0) }),
                                 in: TTSSpeed.range)
                        .frame(width: 140)
                    Text(verbatim: TTSSpeed.label(appState.ttsSpeed))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 42, alignment: .trailing)
                }
            }
            .help("Applies to Speak, Speak Selection, the read-selection shortcut and voice previews.")
        } footer: {
            if appState.ttsEngine == .kokoro, let voice = appState.selectedKokoroVoice {
                Text(verbatim: "\(voice.id) · \(voice.locale)")
                    .monospaced()
            } else if let voice = appState.selectedPiperVoice {
                Text(verbatim: "\(voice.id) · \(voice.locale)")
                    .monospaced()
            }
        }
    }

    private var voiceGroups: [GroupedMenuPicker<String>.OptionGroup] {
        if appState.ttsEngine == .kokoro {
            return appState.kokoroVoiceGroups.map { group in
                .init(name: group.name, options: group.voices.map { ($0.name, $0.name) })
            }
        }
        return appState.piperVoiceGroups.map { group in
            .init(name: group.name, options: group.voices.map { ($0.id, $0.displayName) })
        }
    }

    // MARK: - Speech to Text

    private var speechToTextSection: some View {
        SettingsGroup("Speech to Text") {
            // A selected model that is not downloaded stays selected and says so.
            menuRow(L("Model"), label: "Model", selection: $appState.sttModel,
                    options: appState.sttModelChoices.map { ($0, appState.sttModelLabel($0)) })
                .disabled(appState.sttState != .idle)

            menuRow(L("Dictation language"), label: "Dictation language", selection: $appState.sttLanguage,
                    options: DictationLanguages.all.map { ($0.code, L($0.name)) })
                .disabled(appState.sttState != .idle)

            SettingsToggleRow("Play a sound when dictation finishes", isOn: $appState.dictationChimeEnabled)

            SettingsToggleRow("Also copy each transcript to the clipboard", isOn: $appState.autoCopyTranscripts)

            SettingsToggleRow("Verify before inserting", isOn: $appState.verifyBeforeInsert)
        } footer: {
            Text("With verification on, text is inserted automatically only when the app, window and text field you started in are still in front. Otherwise Voice Hub keeps the transcript and offers Insert.")
        }
    }

    // MARK: - Macros

    /// Global shortcuts for every action, up to two each (owner, 2026-10-01).
    private func macrosSection(_ actions: [MacroAction]) -> some View {
        SettingsGroup("Macros") {
            ForEach(actions) { action in
                let note = macroNoteDetail(for: action)
                SettingsRow(LocalizedStringKey(action.titleKey), detail: note.map { Text(verbatim: $0.text) },
                            detailTone: note?.isWarning == true ? .warning : nil) {
                    HStack(spacing: 8) {
                        ForEach(0..<MacroBindings.slotCount, id: \.self) { index in
                            macroSlotControl(MacroSlot(action, index))
                        }
                    }
                }
                if appState.capturingMacro?.action == action {
                    specialKeyRow
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                // A key sent to its recording target that a keyboard kept
                // after recording ended: no slot to say it on (#6).
                ForEach(appState.specialKeysKeptMapped, id: \.self) { key in
                    StatusLine(.warning, verbatim: SpecialKeyMessage.stillMapped(shown: key.titleKey).localized)
                }
                Text("Shortcuts work in any app. Click a slot, then press the keys. Mouse buttons that send key presses work too.")
                Text("For the Mic, Do Not Disturb or Spotlight key, click a slot, then press the key (or choose it under Special key). While such a key is assigned, its macOS function does not work. It works again when you clear the shortcut or quit Voice Hub.")
            }
        }
    }

    private func macroSlotControl(_ slot: MacroSlot) -> some View {
        let capturing = appState.capturingMacro == slot
        let shortcut = appState.macroBindings.shortcut(slot)
        return HStack(spacing: 2) {
            Button {
                if capturing { appState.endMacroCapture() } else { appState.beginMacroCapture(slot) }
            } label: {
                // Equal-width slots keep the two columns aligned row to row.
                Text(verbatim: capturing ? L("Press keys…") : (shortcut?.display ?? L("Add")))
                    .frame(minWidth: 96)
            }
            // Capturing is lit: the accent CRT button in Retro, the pending
            // orange in Standard (as before the kit).
            .buttonStyle(ThemedButtonStyle(prominent: capturing))
            .tint(capturing ? StatusTone.warning.color : nil)
            // Always laid out, so assigning or clearing never shifts the row.
            Button {
                appState.setMacroShortcut(nil, for: slot)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.voiceControl)
            .controlSize(.small)
            .help("Clear this shortcut")
            .accessibilityLabel(Text("Clear this shortcut"))
            .opacity(shortcut == nil || capturing ? 0 : 1)
            .disabled(shortcut == nil || capturing)
        }
    }

    /// Shown under an action while one of its slots is recording: the special
    /// top-row keys (#6), which send no key code the recorder could see.
    private var specialKeyRow: some View {
        SettingsRow("Special key") {
            ThemedMenuPicker(L("Special key"), selection: Binding<SpecialKey?>(
                get: { nil },
                set: { key in if let key { appState.chooseSpecialKey(key) } }),
                options: specialKeyChoices, openMenu: $openMenu)
        }
        .zIndex(openMenu == L("Special key") ? 1 : 0)
    }

    private var specialKeyChoices: [(value: SpecialKey?, label: String)] {
        var choices: [(value: SpecialKey?, label: String)] = [(value: nil, label: L("Choose a key"))]
        for key in SpecialKey.allCases { choices.append((value: key, label: L(key.titleKey))) }
        return choices
    }

    private struct MacroNote {
        let text: String
        let isWarning: Bool
    }

    /// The one line under an action: what to press, a refusal, a clash or a
    /// registration problem. Nil when everything is fine.
    private func macroNoteDetail(for action: MacroAction) -> MacroNote? {
        if let slot = appState.capturingMacro, slot.action == action {
            if let refusal = appState.macroCaptureRefusal {
                return MacroNote(text: refusal.localized, isWarning: true)
            }
            switch appState.macroCaptureProblem {
            case .needsModifier:
                return MacroNote(text: L("Add ⌘, ⌥ or ⌃. A plain key would stop you typing it."), isWarning: true)
            case .systemShortcut:
                return MacroNote(text: L("That is a standard macOS shortcut. Pick another."), isWarning: true)
            case nil:
                return MacroNote(text: L("Press the keys to use. Esc cancels."), isWarning: false)
            }
        }
        // A special key cleared here whose mapping a keyboard kept (#19).
        if let key = SpecialKey.allCases.first(where: { appState.specialKeysLeftMapped[$0]?.action == action }) {
            return MacroNote(text: SpecialKeyMessage.stillMapped(shown: key.titleKey).localized, isWarning: true)
        }
        for index in 0..<MacroBindings.slotCount {
            let slot = MacroSlot(action, index)
            guard let shortcut = appState.macroBindings.shortcut(slot) else { continue }
            if let other = appState.macroBindings.conflicts(for: slot).first(where: { $0.action != action }) {
                return MacroNote(text: L("%@ is also used by %@.", shortcut.display, L(other.action.titleKey)),
                                 isWarning: true)
            }
            let registration = appState.macroRegistration[slot]
            if registration?.takenElsewhere == true {
                return MacroNote(text: L("%@ is already used by another app or macOS.", shortcut.display), isWarning: true)
            }
            switch registration {
            case .failed(let status):
                return MacroNote(text: L("%@ could not be turned on (error %@).", shortcut.display, "\(status)"),
                                 isWarning: true)
            case .specialKeyUnavailable(let problem):
                let usedBy = appState.macroBindings.user(of: problem)
                return MacroNote(text: SpecialKeyMessage.problem(problem, shown: shortcut.special?.titleKey ?? "",
                                                                 usedBy: usedBy).localized,
                                 isWarning: true)
            default:
                break
            }
        }
        if action.needsWhisper, !appState.whisperLoaded, appState.macroBindings.primary(action) != nil {
            return MacroNote(text: L("Off while Whisper is off."), isWarning: false)
        }
        // Say plainly what macOS no longer does with an assigned special key.
        for index in 0..<MacroBindings.slotCount {
            if let key = appState.macroBindings.shortcut(MacroSlot(action, index))?.special {
                return MacroNote(text: L(key.lostFunctionKey), isWarning: false)
            }
        }
        return nil
    }

    // MARK: - Audio devices

    private var microphoneSection: some View {
        SettingsGroup("Microphone") {
            menuRow(L("Microphone"), label: "Microphone", selection: $appState.inputDeviceUID,
                    options: deviceOptions(pane.inputDevices, selected: appState.inputDeviceUID,
                                           automatic: L("Automatic")))
                .disabled(appState.sttState != .idle)
        } footer: {
            Text("Applies to Voice Hub only; your Mac's default devices are not changed.")
        }
    }

    private var speakerSection: some View {
        SettingsGroup("Speaker") {
            menuRow(L("Speaker"), label: "Speaker", selection: $appState.outputDeviceUID,
                    options: deviceOptions(pane.outputDevices, selected: appState.outputDeviceUID,
                                           automatic: L("System default")))
        } footer: {
            Text("Applies to Voice Hub only; your Mac's default devices are not changed.")
        }
    }

    /// The automatic choice, the connected devices, and the saved device when
    /// it is not connected (so the saved choice stays visible).
    private func deviceOptions(_ devices: [Services.AudioDeviceOption], selected: String,
                               automatic: String) -> [(value: String, label: String)] {
        var options: [(value: String, label: String)] = [("", automatic)]
        options += devices.map { ($0.uid, $0.name) }
        if !selected.isEmpty && !devices.contains(where: { $0.uid == selected }) {
            options.append((selected, L("Saved device (not connected)")))
        }
        return options
    }

    // MARK: - Local API server

    private var serverSection: some View {
        SettingsGroup("Local API Server") {
            SettingsToggleRow("Enable local API", isOn: Binding(get: { appState.serverEnabled },
                                                                 set: { appState.setServerEnabled($0) }))
            if appState.serverEnabled {
                SettingsToggleRow("Local network (Wi-Fi/LAN)",
                                  detail: appState.serverBindScope.lan && remoteClosedForLackOfKeys
                                    ? Text("Closed: no device is paired yet.") : nil,
                                  detailTone: .warning,
                                  isOn: Binding(get: { appState.serverBindScope.lan },
                                                set: { appState.serverBindScope.lan = $0 }))
                SettingsToggleRow("Tailscale",
                                  detail: appState.serverBindScope.tailscale && remoteClosedForLackOfKeys
                                    ? Text("Closed: no device is paired yet.") : nil,
                                  detailTone: .warning,
                                  isOn: Binding(get: { appState.serverBindScope.tailscale },
                                                set: { appState.serverBindScope.tailscale = $0 }))

                SettingsRow("Address") {
                    Text(appState.serverStatusText)
                        .monospaced()
                        .foregroundStyle(appState.serverStatusFailed
                                         ? AnyShapeStyle(StatusTone.problem.color(in: visualTheme))
                                         : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                }

                SettingsRow("Port") {
                    TextField("Port", value: $appState.serverPort, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.themed)
                        .frame(width: 80)
                }

                SettingsToggleRow("Require a key from this Mac too",
                                  detail: Text("Guards against other accounts on this Mac and casual scripts, not against software running as you: it can use the voice-hub command."),
                                  isOn: $appState.requireLocalKey)

                DevicePairingCard()
                APIKeysEditor(openMenu: $openMenu)

                SettingsRow("Access log") {
                    HStack(spacing: 10) {
                        Text(String(format: L("%d recent entries"), pane.accessLogCount))
                            .foregroundStyle(.secondary)
                        Button("Show access log") {
                            NSWorkspace.shared.open(ServerAccessLog.shared.prepareFile())
                            pane.refreshAccessLogCount()
                        }
                        .buttonStyle(.voiceControl)
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if appState.serverEnabled {
                    if remoteClosedForLackOfKeys {
                        StatusLine(.warning, networkSecurityMessage)
                    } else {
                        Label(networkSecurityMessage, systemImage: "lock.fill")
                    }
                }
                Text(networkDescription)
            }
        }
    }

    // MARK: - Interface

    /// #101: the app links `~/.local/bin/voice-hub` by itself at launch; this
    /// row shows where it is and removes it or puts it back
    /// (`CommandLineToolLink`, the same rules as `voice-hub cli …`).
    private var commandLineToolSection: some View {
        let row = commandLineTool
        return VStack(alignment: .leading, spacing: 4) {
            SettingsRow(Text(verbatim: CommandLineToolLink.displayPath),
                        detail: Text(verbatim: L(row.detailKey)), detailTone: row.warning ? .warning : nil) {
                switch row.action {
                case .install:
                    Button("Install") { changeCommandLineTool(install: true) }
                        .buttonStyle(.voiceControl)
                case .remove:
                    Button("Remove") { changeCommandLineTool(install: false) }
                        .buttonStyle(.voiceControl)
                case .none:
                    EmptyView()
                }
            }
            if let commandLineInstallMessage {
                StatusLine(.warning, verbatim: commandLineInstallMessage)
                    .themedText(.caption)
            }
            Text("If your shell can't find voice-hub, add ~/.local/bin to your PATH.")
                .themedText(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 7)
        .onAppear { refreshCommandLineTool() }
    }

    private func refreshCommandLineTool() {
        commandLineTool = CommandLineToolSettings.current()
    }

    private func changeCommandLineTool(install: Bool) {
        let link = CommandLineToolLink.forThisApp()
        do {
            if install { try link.install() } else { try link.remove() }
            commandLineInstallMessage = nil
            appState.logDiagnostic("Command-line tool: \(install ? "installed" : "removed") in Settings")
        } catch let failure as CommandLineToolLink.Failure {
            commandLineInstallMessage = L(CommandLineToolSettings.failureKey(failure.kind))
        } catch {
            commandLineInstallMessage = L(CommandLineToolSettings.failureKey(.failed))
        }
        refreshCommandLineTool()
    }

    /// The app language, then where Voice Hub shows itself (Dock, menu bar).
    /// Theme, accent colour, the CRT sweep and the menu-bar icon colour are
    /// the Appearance group below.
    private var interfaceSection: some View {
        SettingsGroup("Interface") {
            menuRow(L("App language"), label: "App language", selection: $appState.appLanguage,
                    options: [("system", L("System")), ("en", "English"), ("fr", "Français")])

            if appState.languageChangePending {
                HStack(spacing: 10) {
                    StatusLine(.warning, "Language changes apply after relaunch.")
                        .themedText(.label)
                    Spacer(minLength: 8)
                    Button("Relaunch") { appState.relaunchApp() }
                        .buttonStyle(.voiceControlProminent)
                }
                .padding(.vertical, 7)
            }

            SettingsToggleRow("Show in Dock", isOn: $appState.showInDock)
            SettingsToggleRow("Show in menu bar", isOn: $appState.showInMenuBar)
        } footer: {
            Text("Dock, menu bar and window are independent. Reopen Voice Hub or run voice-hub app open to show the window.")
        }
    }

    // MARK: - Storage

    private var storageSection: some View {
        SettingsGroup("Storage") {
            SettingsRow("Storage") {
                HStack(spacing: 10) {
                    if let bytes = pane.storageBytes {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                    } else {
                        // First measurement still running (off the main thread).
                        WorkingIndicator()
                    }
                    Button("Clear history") { confirmClearHistory = true }
                        .buttonStyle(.voiceControl)
                        .disabled(appState.recentTranscripts.isEmpty)
                }
            }
        } footer: {
            Text("Transcript history and app support, excluding models.")
        }
    }

    // MARK: - Updates

    private var updatesSection: some View {
        SettingsGroup("Updates") {
            if UpdateCheck.isPublicBuild {
                HStack(alignment: .center, spacing: 10) {
                    updateStatus
                        .themedText(.label)
                    Spacer(minLength: 8)
                    if checkingForUpdates {
                        WorkingIndicator()
                    } else {
                        Button("Check for Updates") { checkForUpdates() }
                            .buttonStyle(.voiceControl)
                    }
                }
                .padding(.vertical, 7)
            } else {
                Text("This is a local build. It is updated from source, not from GitHub releases.")
                    .themedText(.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 7)
            }
        } footer: {
            Text("Voice Hub checks GitHub for updates only when you click Check for Updates or run voice-hub update check. It never downloads or installs anything by itself.")
        }
    }

    @ViewBuilder private var updateStatus: some View {
        switch updateOutcome {
        case nil:
            Text("Not checked yet")
        case .upToDate:
            Text("Voice Hub is up to date.")
        case .updateAvailable(let version, let page):
            VStack(alignment: .leading, spacing: 4) {
                Text("Version \(version) is available.")
                Button("Open Download Page") { NSWorkspace.shared.open(page) }
                    .buttonStyle(.link)
            }
        case .noPublishedRelease:
            Text("No published release found yet.")
        case .failed:
            StatusLine(.warning, "Couldn’t reach GitHub. Try again later.")
        }
    }

    private func checkForUpdates() {
        checkingForUpdates = true
        UpdateCheck.check { outcome in
            updateOutcome = outcome
            checkingForUpdates = false
        }
    }

    // MARK: - Server wording

    /// A remote switch is on, but no usable key exists yet and no pairing
    /// code is waiting (#96: a waiting code opens them).
    private var remoteClosedForLackOfKeys: Bool {
        appState.serverBindScope.allowsRemote && !appState.hasUsableAPIKey && !appState.pairingOpen
    }

    private var networkSecurityMessage: LocalizedStringKey {
        if remoteClosedForLackOfKeys {
            return "Local network and Tailscale stay closed until you pair a device. Only this Mac can connect."
        }
        if appState.serverBindScope.allowsRemote {
            return "Other devices must send an API key. /health stays open for discovery."
        }
        return appState.requireLocalKey
            ? "Only this Mac can connect, and it must send an API key."
            : "Only this Mac can connect. Apps on this Mac need no key."
    }

    private var networkDescription: LocalizedStringKey {
        appState.serverBindScope == .loopback
            ? "Serves enabled models only to clients on this Mac. Enable Local network or Tailscale to allow other machines."
            : "Serves enabled models to allowed Local network or Tailscale clients — POST /stt and /tts."
    }
}

// MARK: - Add a device (Local API Server, #96)

/// The Mac as a speech server: Add a device… opens a pairing window and
/// shows its one-time code (E3–E4c). No key is shown: the other device gets
/// its own when it uses the code. Cancel, or leaving Settings, ends the code.
private struct DevicePairingCard: View {
    @EnvironmentObject var appState: VoiceAppState
    @State private var naming = false
    @State private var name = ""
    @State private var refusal: DevicePairing.Refusal?
    /// The code on screen. Memory only, and only while this card shows.
    @State private var shown: DevicePairing.Shown?
    @State private var copied = false

    var body: some View {
        if let shown {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                codeRows(shown, stage: DevicePairing.stage(shown, status: appState.pairing.status, now: context.date))
            }
            .onDisappear { endCode() }
        } else if naming {
            nameRows
        } else {
            SettingsRow("Devices", detail: Text("Pair a device to let it use this Mac's speech. It gets its own key.")) {
                Button("Add a device…") { name = ""; refusal = nil; naming = true }
                    .buttonStyle(.voiceControl)
            }
        }
    }

    /// E3, E3b: the device's name, then the code.
    @ViewBuilder private var nameRows: some View {
        SettingsRow("Device name", detail: Text("Allowed: speech-to-text and read-aloud. Letters, digits, dots, dashes and underscores.")) {
            TextField("Device name", text: $name, prompt: Text(verbatim: "my-macbook"))
                .labelsHidden()
                .textFieldStyle(.themed)
                .autocorrectionDisabled()
                .frame(width: 200)
                .onSubmit { open(replace: false) }
        }
        HStack(spacing: 10) {
            Group {
                if let refusal {
                    StatusLine(.warning, verbatim: DevicePairing.words(refusal))
                } else {
                    Text("The other device types the code, or opens the link.")
                }
            }
            .themedText(.caption)
            Spacer(minLength: 8)
            Button("Cancel") { naming = false; refusal = nil }
                .buttonStyle(.voiceControl)
            if case .alreadyPaired = refusal {
                Button("Pair again") { open(replace: true) }
                    .buttonStyle(.voiceControlProminent)
            } else {
                Button("Show pairing code") { open(replace: false) }
                    .buttonStyle(.voiceControlProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.vertical, 7)
    }

    /// E4, E4b, E4c.
    @ViewBuilder
    private func codeRows(_ shown: DevicePairing.Shown, stage: DevicePairing.Stage) -> some View {
        switch stage {
        case .waiting(let secondsLeft):
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Pairing code for %@", shown.client)).themedText(.label)
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: shown.code)
                        .font(.system(.title2, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Text(verbatim: L("works once · %@ left", DevicePairing.timeLeft(secondsLeft)))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                Text("On the other Mac: Voice Hub → Settings → Models → Add a server…, type this Mac's address and the code. Or send it the link; treat it like a password until it is used.")
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Button(copied ? LocalizedStringKey("Copied") : LocalizedStringKey("Copy link")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(shown.link, forType: .string)
                        copied = true
                    }
                    .buttonStyle(.voiceControl)
                    Button("Cancel") { endCode() }
                        .buttonStyle(.voiceControl)
                        .help("Ends the code. Nothing was created.")
                }
            }
            .padding(.vertical, 7)
        case .paired:
            finished(StatusLine(.good, verbatim: L("%@ is paired.", shown.client)), again: false)
        case .expired:
            finished(StatusLine(.warning, "The code has expired. Nothing was created."), again: true)
        case .tooManyWrongCodes:
            finished(StatusLine(.warning, "The code was closed after 5 wrong tries. Nothing was created."), again: true)
        case .replaced:
            finished(StatusLine(.warning, "A newer pairing code took this one's place. It no longer works."), again: true)
        }
    }

    private func finished<Line: View>(_ line: Line, again: Bool) -> some View {
        HStack(spacing: 10) {
            line.themedText(.label)
            Spacer(minLength: 8)
            if again, let client = shown?.client {
                Button("New code") { name = client; self.shown = nil; open(replace: false) }
                    .buttonStyle(.voiceControl)
            }
            Button(again ? LocalizedStringKey("Close") : LocalizedStringKey("Done")) { shown = nil; copied = false }
                .buttonStyle(.voiceControlProminent)
        }
        .padding(.vertical, 7)
    }

    private func open(replace: Bool) {
        let client = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let json = try appState.openPairing(client: client, replace: replace)
            guard let opened = DevicePairing.shown(from: json) else {
                appState.pairing.close()
                refusal = .failed
                return
            }
            copied = false
            refusal = nil
            naming = false
            shown = opened
        } catch {
            refusal = DevicePairing.refusal(error, client: client)
            naming = true
        }
    }

    /// Cancel, or the card going away: a code still waiting ends; nothing
    /// was created. A used or ended code is left as it is.
    private func endCode() {
        if let shown, case .waiting = DevicePairing.stage(shown, status: appState.pairing.status, now: Date()) {
            appState.pairing.close()
            appState.apiKeysDidChange()
        }
        shown = nil
        copied = false
    }
}

// MARK: - API keys (Local API Server)

/// The named API keys other devices use (spec §4): list with Revoke, an inline
/// Create form (no sheets in a popover), and the new secret shown once.
private struct APIKeysEditor: View {
    @EnvironmentObject var appState: VoiceAppState
    /// The Settings pane's open Retro menu (the Expires picker).
    @Binding var openMenu: String?
    @State private var creating = Self.renderShowsCreateForm
    @State private var name = ""
    @State private var allowSTT = true
    @State private var allowTTS = true
    @State private var expiry = KeyExpiry.never
    @State private var formError: String?
    @State private var revoking: APIKey?
    @State private var revokeError: String?
    @State private var copied = false

    enum KeyExpiry: Int, CaseIterable, Identifiable {
        case never = 0, days30 = 30, days90 = 90, year = 365
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .never: return L("Never")
            case .days30: return L("In 30 days")
            case .days90: return L("In 90 days")
            case .year: return L("In 1 year")
            }
        }
        func date(from now: Date) -> Date? {
            self == .never ? nil : Calendar.current.date(byAdding: .day, value: rawValue, to: now)
        }
    }

    /// RenderCheck only: VOICEHUB_RENDER_KEYS=form opens the Create form.
    private static var renderShowsCreateForm: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["VOICEHUB_RENDER_KEYS"] == "form"
        #else
        return false
        #endif
    }

    /// Revoked keys stay in the store (and in `voice-hub keys list`) but not here.
    private var visibleKeys: [APIKey] { appState.apiKeyList.filter { $0.revokedAt == nil } }

    var body: some View {
        SettingsRow("API keys", detail: Text(visibleKeys.isEmpty
                                              ? LocalizedStringKey("Other devices need a key. Apps on this Mac don't.")
                                              : LocalizedStringKey("Other devices send one of these keys."))) {
            if !creating {
                Button("Create key…") { startCreating() }
                    .buttonStyle(.voiceControl)
            }
        }
        .alert(revoking.map { L("Revoke %@?", $0.name) } ?? "",
               isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
               presenting: revoking) { key in
            Button("Revoke", role: .destructive) { revoke(key) }
            Button("Cancel", role: .cancel) { }
        } message: { key in
            // E6, E6b: also says when this is the last key and the networks close.
            Text(verbatim: DeviceWords.revokeMessage(key, keys: appState.apiKeyList,
                                                     remoteOn: appState.serverBindScope.allowsRemote, now: Date()))
        }
        .alert("Could not revoke the key", isPresented: Binding(
            get: { revokeError != nil }, set: { if !$0 { revokeError = nil } })) {
            Button("OK") { revokeError = nil }
        } message: {
            Text(revokeError ?? "")
        }

        if creating { createForm }
        if let fresh = appState.freshAPIKeySecret { secretRow(fresh) }

        ForEach(visibleKeys, id: \.id) { key in
            SettingsRow(Text(verbatim: key.name), detail: Text(verbatim: detail(for: key))) {
                Button("Revoke") { revoking = key }
                    .buttonStyle(.voiceControl)
            }
        }
    }

    @ViewBuilder private var createForm: some View {
        SettingsRow("Key name") {
            TextField("Key name", text: $name, prompt: Text(verbatim: "desk-pi"))
                .labelsHidden()
                .textFieldStyle(.themed)
                .frame(width: 200)
        }
        SettingsToggleRow("Speech to text", isOn: $allowSTT)
        SettingsToggleRow("Text to speech", isOn: $allowTTS)
        SettingsRow("Expires") {
            ThemedMenuPicker(L("Expires"), selection: $expiry,
                             options: KeyExpiry.allCases.map { ($0, $0.title) }, openMenu: $openMenu)
        }
        .zIndex(openMenu == L("Expires") ? 1 : 0)
        HStack(spacing: 10) {
            Group {
                if let formError {
                    StatusLine(.warning, verbatim: formError)
                } else {
                    Text("Letters, digits, dots, dashes and underscores.")
                }
            }
            .themedText(.caption)
            Spacer(minLength: 8)
            Button("Cancel") { creating = false; formError = nil }
                .buttonStyle(.voiceControl)
            Button("Create") { create() }
                .buttonStyle(.voiceControlProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || (!allowSTT && !allowTTS))
        }
        .padding(.vertical, 7)
    }

    private func secretRow(_ fresh: FreshAPIKeySecret) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("New key for %@", fresh.name)).themedText(.label)
            HStack(spacing: 8) {
                Text(verbatim: fresh.secret)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(copied ? LocalizedStringKey("Copied") : LocalizedStringKey("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fresh.secret, forType: .string)
                    copied = true
                }
                .buttonStyle(.voiceControl)
            }
            HStack(alignment: .firstTextBaseline) {
                StatusLine(.warning, "Copy it now. Voice Hub keeps only a fingerprint and can't show it again.")
                    .themedText(.label)
                Spacer(minLength: 8)
                Button("Done") { appState.freshAPIKeySecret = nil; copied = false }
                    .buttonStyle(.voiceControlProminent)
            }
        }
        .padding(.vertical, 7)
    }

    private func startCreating() {
        name = ""
        allowSTT = true
        allowTTS = true
        expiry = .never
        formError = nil
        creating = true
        appState.freshAPIKeySecret = nil
    }

    private func create() {
        var scopes: [APIScope] = []
        if allowSTT { scopes.append(.stt) }
        if allowTTS { scopes.append(.tts) }
        do {
            let created = try appState.createAPIKey(name: name, scopes: scopes, expiresAt: expiry.date(from: Date()))
            copied = false
            appState.freshAPIKeySecret = FreshAPIKeySecret(name: created.key.name, secret: created.secret)
            creating = false
            formError = nil
        } catch let error as APIKeyStoreError {
            formError = Self.message(for: error)
        } catch {
            formError = L("Could not create the key.")
        }
    }

    private func revoke(_ key: APIKey) {
        // By id, never by name lookup: `keys revoke <x>` finds a key named x
        // before the key whose id is x, and this row means this exact key.
        do { _ = try appState.revokeAPIKey(id: key.id) } catch let error as APIKeyStoreError {
            revokeError = Self.message(for: error)
        } catch {
            revokeError = L("Could not revoke the key.")
        }
        revoking = nil
    }

    private static func message(for error: APIKeyStoreError) -> String {
        switch error {
        case .invalidName: return L("Use 1 to 64 letters, digits, dots, dashes or underscores.")
        case .duplicateName: return L("A key with this name already exists.")
        case .invalidScopes: return L("Choose Speech to text, Text to speech, or both.")
        case .expiryInPast: return L("The expiry date is in the past.")
        case .notFound: return L("That key no longer exists.")
        case .notEditable: return L("This key comes from VOICEHUB_SERVER_TOKEN and lasts until Voice Hub quits.")
        case .randomUnavailable, .saveFailed: return L("Could not save the key. Try again.")
        }
    }

    /// "Speech to text · Expires 2 Nov 2026 · Last used 3 min ago".
    private func detail(for key: APIKey) -> String {
        let now = Date()
        var parts: [String] = []
        parts.append(key.scopes.map { $0 == .stt ? L("Speech to text") : L("Text to speech") }
            .joined(separator: ", "))
        if let expires = key.expiresAt {
            let day = expires.formatted(date: .abbreviated, time: .omitted)
            parts.append(expires <= now ? L("Expired %@", day) : L("Expires %@", day))
        } else {
            parts.append(L("No expiry"))
        }
        if let used = key.lastUsedAt {
            let relative = RelativeDateTimeFormatter().localizedString(for: used, relativeTo: now)
            switch key.lastClient {
            case "lan"?: parts.append(L("%@ over Local network", L("Last used %@", relative)))
            case "tailscale"?: parts.append(L("%@ over Tailscale", L("Last used %@", relative)))
            default: parts.append(L("Last used %@", relative))
            }
        } else {
            parts.append(L("Never used"))
        }
        if key.legacy { parts.append(L("Imported from the old access token")) }
        if key.ephemeral { parts.append(L("From VOICEHUB_SERVER_TOKEN, this launch only")) }
        return parts.joined(separator: " · ")
    }
}

private struct SettingsRenderScrollOffsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// RenderCheck only (see `SettingsSection.renderScrollOffset`).
    var settingsRenderScrollOffset: CGFloat {
        get { self[SettingsRenderScrollOffsetKey.self] }
        set { self[SettingsRenderScrollOffsetKey.self] = newValue }
    }
}
