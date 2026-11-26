import SwiftUI
import TicToolsTheme

/// Settings > Models > Speech engine (issues #54, #80, #96): This Mac or the
/// speech servers; the servers in order (first asked first), each with its
/// address, a labelled light (Ready, Offline, Bad key) and Check, Up, Down,
/// Edit, Pair again, Remove; and the add/edit form: name, IP address, port
/// and the one-time pairing code (or a masked key: Use a key instead),
/// Connect. A `voicehub://pair` link opens the form filled in. Built only
/// from the shared settings rows and themed controls, so Retro and Standard
/// each keep their own look. Every control is reachable with Tab; Return in
/// any form field presses Connect.
struct SpeechServersSection: View {
    @ObservedObject var model: SpeechServersModel
    @EnvironmentObject var appState: VoiceAppState
    /// C: the detail's text fields (view state only).
    @State private var renameText = ""
    @State private var newAddress = ""
    /// C6: Remove asks first.
    @State private var removing: SpeechServersModel.Row?

    private enum Field: Hashable { case name, host, port, key, code }
    @FocusState private var focus: Field?

    var body: some View {
        SettingsGroup("Speech engine") {
            SettingsRow("Run speech on", detail: Text(model.location == .servers
                                                       ? LocalizedStringKey("The servers are asked in this order. If none can do it, this Mac's models take over at once.")
                                                       : LocalizedStringKey("Dictation and read-aloud use this Mac's models."))) {
                ThemedSegmentedPicker(L("Run speech on"),
                                      selection: Binding(get: { model.location }, set: { model.setLocation($0) }),
                                      options: [(SpeechEngineLocation.thisMac, L("This Mac")),
                                                (SpeechEngineLocation.servers, L("Speech servers"))])
                    .disabled(model.listUnreadable)
            }

            if model.listUnreadable {
                // Fail closed (#80): the saved list is kept exactly as it is and
                // speech stays on This Mac. Reset is the only way it is replaced.
                SettingsRow("Saved server list", detail: Text("The saved server list could not be read. It was kept as it is, and speech runs on this Mac. Reset the list to start a new one."),
                            detailTone: .warning) {
                    Button("Reset list") { model.resetList() }
                        .buttonStyle(.voiceControl)
                        .help("Replace the unreadable list with an empty one")
                }
            }

            // An open form shows on This Mac too: a pairing link opens it from anywhere.
            if (model.location == .servers || model.isEditing) && !model.listUnreadable {
                if model.rows.isEmpty && !model.isEditing {
                    SettingsRow("Speech servers", detail: Text("No server yet. Add one with the pairing code its server shows.")) {
                        EmptyView()
                    }
                }
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                    serverRow(row, index: index)
                    if model.rendersInline, model.detailID == row.id {
                        detail(row)
                    }
                }
                backupLine

                if model.rendersInline, model.isEditing {
                    form
                }
                SettingsRow("Add a server", detail: Text(verbatim: L("On the server, run %@. It shows a one-time code to type here.",
                                                                     "voice-hub --yes pair " + model.thisMacName))) {
                    Button("Add…") { model.startAdding(); focus = .host }
                        .buttonStyle(.voiceControlProminent)
                        .disabled(!model.canAdd || model.isEditing)
                }

                if let error = model.formError, !model.isEditing {
                    errorLine(error)
                }
                if let notice = model.notice, !model.isEditing {
                    messageLine(notice, warning: true)
                }
            }
        } footer: {
            Text("Use each server's numeric address (LAN or Tailscale) and its Voice Hub port. Each server's key stays in this Mac's Keychain only.")
        }
        .onAppear { model.open() }
        // B: Add a server, Edit, Pair again… (a sheet; inline for RenderCheck).
        .sheet(isPresented: Binding(get: { model.isEditing && !model.rendersInline },
                                    set: { if !$0, model.isEditing { model.cancelEditing() } })) {
            ServerSheet(title: formTitle, close: nil) { form }
                .environmentObject(appState)
        }
        // C, D: one server's addresses, key and name.
        .sheet(item: Binding(get: { model.rendersInline ? nil : model.detailID.flatMap(model.row) },
                             set: { if $0 == nil { model.closeDetail() } })) { row in
            ServerSheet(title: LocalizedStringKey(row.server.displayName), close: { model.closeDetail() }) {
                // C1's first line: the light, the path in use, Check.
                SettingsRow(Text(verbatim: row.server.displayName),
                            detail: Text(verbatim: Self.pathWords(row.id) ?? Self.address(row.server)) + Text(verbatim: " · ")
                                + Text(LocalizedStringKey(row.light.detailKey)),
                            detailTone: row.light.detailIsWarning ? .warning : nil) {
                    HStack(spacing: 6) {
                        ServerLightView(light: row.light, name: row.server.displayName)
                        Button("Check") { model.recheck(row.id) }
                            .buttonStyle(.voiceControl)
                            .disabled(row.light == .checking)
                    }
                }
                detail(row)
            }
            .environmentObject(appState)
        }
    }

    @ViewBuilder
    private func serverRow(_ row: SpeechServersModel.Row, index: Int) -> some View {
        SettingsRow(Text(verbatim: "\(index + 1). \(row.server.displayName)"),
                    detail: Text(verbatim: Self.pathWords(row.id) ?? Self.address(row.server)) + Text(verbatim: " · ")
                        + Text(LocalizedStringKey(row.light.detailKey)),
                    detailTone: row.light.detailIsWarning ? .warning : nil) {
            HStack(spacing: 6) {
                ServerLightView(light: row.light, name: row.server.displayName)
                Button("Check") { model.recheck(row.id) }
                    .buttonStyle(.voiceControl)
                    .disabled(row.light == .checking)
                Button { model.move(row.id, by: -1) } label: { Text(verbatim: "↑") }
                    .buttonStyle(.voiceControl)
                    .help("Ask this server sooner")
                    .accessibilityLabel(Text("Move up"))
                    .disabled(index == 0)
                Button { model.move(row.id, by: 1) } label: { Text(verbatim: "↓") }
                    .buttonStyle(.voiceControl)
                    .help("Ask this server later")
                    .accessibilityLabel(Text("Move down"))
                    .disabled(index == model.rows.count - 1)
                Button("Edit") { model.startEditing(row.id); focus = .name }
                    .buttonStyle(.voiceControl)
                Button("Pair again…") { model.startPairingAgain(row.id); focus = .code }
                    .buttonStyle(.voiceControl)
                    .help("Get a new key from the server with a one-time code")
                    .disabled(row.server.isDamaged)
                Button("Remove") { removing = row }
                    .buttonStyle(.voiceControl)
                    .help("Remove this server and its key from this Mac")
                Button { renameText = row.server.name; newAddress = ""; model.toggleDetail(row.id) } label: {
                    Text(verbatim: model.detailID == row.id ? "⌄" : "›")
                }
                .buttonStyle(.voiceControl)
                .help("Addresses, key and name")
                .accessibilityLabel(Text("Details"))
            }
        }
        .alert(removing.map { L("Remove %@?", $0.server.displayName) } ?? "",
               isPresented: Binding(get: { removing?.id == row.id }, set: { if !$0 { removing = nil } }),
               presenting: removing) { target in
            Button("Remove", role: .destructive) { model.remove(target.id); removing = nil }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: { target in
            Text(verbatim: SpeechServersModel.removeWarning(target.server))
        }
    }

    /// A3: what this Mac does when no server answers, read from what is installed.
    private var backupLine: some View {
        let installed = ModelCatalog.availableWhisperModels()
        let stt = installed.contains(appState.sttModel) ? appState.sttModel.displayName : nil
        let tts: String?
        switch appState.ttsEngine {
        case .kokoro: tts = ModelCatalog.kokoroAvailable() ? "Kokoro" : nil
        case .piper: tts = Services.availablePiperVoices().isEmpty || Services.piperPython() == nil ? nil : "Piper"
        }
        let line = SpeechBackupLine.text(sttModel: stt, ttsEngine: tts, noServerYet: model.rows.isEmpty)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: line.text)
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if line.download != nil {
                Button("Download in Models") { appState.settingsPage = .models }
                    .buttonStyle(.voiceControl)
                    .help("The models are listed below on this page")
            }
        }
        .padding(.vertical, 7)
    }

    /// C1, C7, C8, D: one server's addresses, key and name.
    @ViewBuilder
    private func detail(_ row: SpeechServersModel.Row) -> some View {
        ForEach(ServerAddressRow.rows(row.server)) { address in
            SettingsRow(Text(verbatim: address.label),
                        detail: Text(verbatim: address.host + (address.dnsName.map { " · " + $0 } ?? "") + " · " + address.origin)) {
                if address.removable {
                    Button("Remove") { model.removeTypedAddress(address.host, from: row.id) }
                        .buttonStyle(.voiceControl)
                }
            }
        }
        if row.server.serverID != nil {
            SettingsRow("Add an address") {
                HStack(spacing: 8) {
                    TextField("Add an address", text: $newAddress, prompt: Text(verbatim: "192.0.2.27"))
                        .labelsHidden()
                        .textFieldStyle(.themed)
                        .autocorrectionDisabled()
                        .frame(width: 160)
                        .onSubmit { model.addAddress(newAddress, to: row.id) }
                    Button("Add") { model.addAddress(newAddress, to: row.id) }
                        .buttonStyle(.voiceControl)
                        .disabled(model.detailBusy || newAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } else {
            SettingsRow("Older server", detail: Text(verbatim: L("Voice Hub on %@ doesn't report its addresses yet, so this Mac uses only this one. Update Voice Hub there to use the local network and Tailscale automatically.", row.server.displayName))) {
                EmptyView()
            }
        }
        SettingsRow("Key", detail: Text(verbatim: row.hasKey
                                             ? (row.server.keyName.map { $0 + " · " } ?? "") + L("Saved in this Mac's Keychain")
                                             : L("No key: this Mac has no key for %@, or can't read it from the Keychain. Speech skips this server.", row.server.displayName)),
                    detailTone: row.hasKey ? nil : .warning) {
            Button("Pair again…") {
                // One sheet at a time: the detail closes, then the Add sheet opens.
                model.closeDetail()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.startPairingAgain(row.id) }
            }
            .buttonStyle(.voiceControl)
        }
        let renameCheck = ServerRename.check(renameText, id: row.id, in: SpeechServerSettings(location: model.location, servers: model.rows.map(\.server)))
        SettingsRow("Name on this Mac", detail: renameDetail(renameCheck, row: row), detailTone: renameCheck == .ok ? nil : .warning) {
            HStack(spacing: 8) {
                TextField("Name on this Mac", text: $renameText, prompt: Text(verbatim: row.server.reportedName ?? L("Server's own name")))
                    .labelsHidden()
                    .textFieldStyle(.themed)
                    .autocorrectionDisabled()
                    .frame(width: 160)
                    .onSubmit { if renameCheck != .tooLong { model.rename(row.id, to: renameText) } }
                Button("Save") { model.rename(row.id, to: renameText) }
                    .buttonStyle(.voiceControl)
                    .disabled(renameCheck == .tooLong || renameText == row.server.name)
            }
        }
        if let message = model.detailMessage {
            messageLine(message, warning: !model.detailBusy)
        }
    }

    private func renameDetail(_ check: ServerRename.Check, row: SpeechServersModel.Row) -> Text {
        switch check {
        case .ok:
            return Text(verbatim: L("Empty = the server's own name (%@).", row.server.reportedName ?? row.server.host))
        case .tooLong:
            return Text(verbatim: L("Too long: at most %lld characters.", SpeechServer.maximumNameLength))
        case .duplicate(let other):
            return Text(verbatim: L("Another server is already called %@. Both will show that name; they stay separate.", other))
        }
    }

    @ViewBuilder
    private var form: some View {
        if model.linkUnusable {
            SettingsRow("Pairing link", detail: Text("This pairing link can't be used. On the server run voice-hub pair again."),
                        detailTone: .warning) {
                Button("Close") { focus = nil; model.cancelEditing() }
                    .buttonStyle(.voiceControl)
            }
        } else if let link = model.link {
            linkForm(link)
        } else {
            addressForm
        }
    }

    /// B4l: opened from a `voicehub://pair` link. The code is in the link
    /// and is never shown; nothing is sent until Connect.
    private func linkForm(_ link: ServerPairingLink) -> some View {
        Group {
            SettingsRow(Text(verbatim: L("Pair with %@", model.pairServerName)
                             + (link.platform == "macos" ? " (Mac)" : link.platform == "linux" ? " (Linux)" : "")),
                        detail: Text(verbatim: link.addressLine)) {
                EmptyView()
            }
            nameRow
            buttons
            if let error = model.formError {
                errorLine(error)
            }
            pairMessageLine
        }
    }

    private var addressForm: some View {
        Group {
            if model.editingID == nil {
                foundRows
            }

            nameRow

            if model.pairingAgainID == nil {
                SettingsRow("IP address") {
                    TextField("IP address", text: $model.hostText, prompt: Text(verbatim: "100.64.0.7"))
                        .labelsHidden()
                        .textFieldStyle(.themed)
                        .autocorrectionDisabled()
                        .frame(width: 180)
                        .focused($focus, equals: .host)
                        .onSubmit(connect)
                }

                SettingsRow("Port") {
                    TextField("Port", text: $model.portText, prompt: Text(verbatim: "\(SpeechServer.defaultPort)"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.themed)
                        .autocorrectionDisabled()
                        .frame(width: 80)
                        .focused($focus, equals: .port)
                        .onSubmit(connect)
                }
            }

            if model.addMethod == .code {
                codeRows
            } else {
                keyRow
            }

            buttons

            if let error = model.formError {
                errorLine(error)
            }
            pairMessageLine
        }
    }

    /// B1–B3: servers found on this network while the form is open.
    @ViewBuilder
    private var foundRows: some View {
        if let state = model.browseState {
            if state == .denied {
                SettingsRow("Found on this network",
                            detail: Text("Voice Hub can't look on the local network. Allow it in System Settings → Privacy & Security → Local Network, or type an address."),
                            detailTone: .warning) {
                    EmptyView()
                }
            } else if model.found.isEmpty {
                SettingsRow("Found on this network",
                            detail: Text(model.lookedLongEnough
                                         ? LocalizedStringKey("Nothing found on this network. Servers show up here when Local network sharing is on. You can still type a Tailscale or LAN address.")
                                         : LocalizedStringKey("Looking on this network…"))) {
                    if !model.lookedLongEnough { WorkingIndicator() }
                }
            } else {
                ForEach(model.found) { row in
                    SettingsRow(Text(verbatim: row.server.name + (row.server.platformLabel.map { " · " + $0 } ?? "")),
                                detail: row.server.pairing ? Text("Found on this network · waiting for a device") : Text("Found on this network")) {
                        if row.addedID != nil {
                            Text("Already added").foregroundStyle(.secondary)
                        } else {
                            Button(model.picked?.serverID == row.id ? LocalizedStringKey("Picked") : LocalizedStringKey("Add")) {
                                model.pick(row.id)
                                focus = .code
                            }
                            .buttonStyle(.voiceControl)
                            .disabled(row.server.host == nil)
                        }
                    }
                }
            }
        }
    }

    private var nameRow: some View {
        SettingsRow("Name", detail: Text("Optional. Empty uses the name the server reports.")) {
            TextField("Name", text: $model.nameText, prompt: Text(verbatim: model.link?.name ?? L("Server's own name")))
                .labelsHidden()
                .textFieldStyle(.themed)
                .autocorrectionDisabled()
                .frame(width: 180)
                .focused($focus, equals: .name)
                .onSubmit(connect)
        }
    }

    /// B4: the command to run on the server (Copy), then the code it shows.
    private var codeRows: some View {
        Group {
            SettingsRow("On the server",
                        detail: Text(verbatim: L("Linux: run this in a terminal. Mac: Settings → Local API → Add a device…, named %@.",
                                                 model.thisMacName))) {
                HStack(spacing: 8) {
                    Text(verbatim: model.pairCommand)
                        .monospaced()
                        .textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.pairCommand, forType: .string)
                    }
                    .buttonStyle(.voiceControl)
                }
            }
            SettingsRow("Pairing code", detail: Text("Type the code it shows. It works once, for 5 minutes.")) {
                HStack(spacing: 8) {
                    TextField("Pairing code", text: $model.codeText, prompt: Text(verbatim: "K7QM-2XFD"))
                        .labelsHidden()
                        .textFieldStyle(.themed)
                        .autocorrectionDisabled()
                        .monospaced()
                        .frame(width: 120)
                        .focused($focus, equals: .code)
                        .onSubmit(connect)
                    Button("Use a key instead") { model.useKeyInstead(); focus = .key }
                        .buttonStyle(.voiceControl)
                        .help("For an older server, or a key made with voice-hub keys create")
                }
            }
        }
    }

    /// B4k, and Edit: a pasted key (masked; the saved one is never read back).
    private var keyRow: some View {
        SettingsRow("Key", detail: Text(model.editingHasSavedKey
                                         ? LocalizedStringKey("Saved in the Keychain. Paste a new key to replace it.")
                                         : LocalizedStringKey("A key made with voice-hub keys create on the server (starts with vhk_)."))) {
            HStack(spacing: 8) {
                SecureField("Key", text: $model.keyText,
                            prompt: model.editingHasSavedKey ? Text("Saved") : Text(verbatim: "vhk_…"))
                    .labelsHidden()
                    .textFieldStyle(.themed)
                    .frame(width: 180)
                    .focused($focus, equals: .key)
                    .onSubmit(connect)
                if model.editingHasSavedKey, let id = model.editingID, model.pairingAgainID == nil {
                    Button("Remove key") { model.forgetKey(id) }
                        .buttonStyle(.voiceControl)
                        .help("Remove the key from the Keychain")
                }
                if model.editingID == nil || model.pairingAgainID != nil {
                    Button("Use a pairing code") { model.usePairingCode(); focus = .code }
                        .buttonStyle(.voiceControl)
                }
            }
        }
    }

    private var buttons: some View {
        SettingsRow(formTitle) {
            HStack(spacing: 10) {
                Button("Cancel") { focus = nil; model.cancelEditing() }
                    .buttonStyle(.voiceControl)
                Button(model.confirmReplaceID != nil ? LocalizedStringKey("Pair again") : LocalizedStringKey("Connect"),
                       action: connect)
                    .buttonStyle(.voiceControlProminent)
                    .disabled(model.isPairing)
            }
        }
    }

    private var formTitle: LocalizedStringKey {
        if model.pairingAgainID != nil { return "Pair again" }
        return model.editingID == nil ? "New server" : "Edit server"
    }

    @ViewBuilder
    private var pairMessageLine: some View {
        if let message = model.pairMessage {
            if model.isPairing {
                HStack(spacing: 5) {
                    WorkingIndicator()
                    Text(verbatim: message).foregroundStyle(.secondary)
                }
                .themedText(.label)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                messageLine(message, warning: true)
            }
        }
    }

    private func messageLine(_ text: String, warning: Bool) -> some View {
        StatusLine(warning ? .warning : .good, verbatim: text)
            .themedText(.label)
            .textSelection(.enabled)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorLine(_ error: ServerFormError) -> some View {
        StatusLine(.warning, LocalizedStringKey(error.messageKey))
            .themedText(.label)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The path the router uses now (#80 §4 A1): "Local network · 192.0.2.27",
    /// with the grey note when an earlier path did not answer; nil before a
    /// round, so the saved address shows instead.
    static func pathWords(_ id: String) -> String? {
        guard let status = SpeechServerRouter.shared.paths?.status(for: id) else { return nil }
        switch status {
        case .ready(let via, _), .olderServer(let via):
            var words = L(via.step.labelKey) + " · " + via.host
            if let ms = SpeechServerRouter.shared.paths?.latency(for: id) { words += " · " + L("%lld ms", ms) }
            return ServerPathRules.fallbackNote(status).map { words + " (" + $0 + ")" } ?? words
        default:
            return nil
        }
    }

    /// `100.64.0.7:8788`, `[2001:db8::7]:8788`, or "No address".
    static func address(_ server: SpeechServer) -> String {
        guard let endpoint = server.endpoint else { return L("No address") }
        let host = endpoint.host.contains(":") ? "[\(endpoint.host)]" : endpoint.host
        return "\(host):\(endpoint.port)"
    }

    private func connect() {
        focus = nil
        model.connect()
    }
}

/// A Settings sheet (#80 PR 4 B, C): the theme's root, one settings group,
/// and Close when the content has no buttons of its own.
private struct ServerSheet<Content: View>: View {
    let title: LocalizedStringKey
    let close: (() -> Void)?
    let content: Content

    init(title: LocalizedStringKey, close: (() -> Void)?, @ViewBuilder content: () -> Content) {
        self.title = title
        self.close = close
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                SettingsGroup(title) { content }
            }
            if let close {
                HStack {
                    Spacer()
                    Button("Close", action: close)
                        .buttonStyle(.voiceControlProminent)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 320, idealHeight: 480)
        .themeRoot(brand: .app, allowsSweep: false)
    }
}

/// One server's light and its label: the tone's glyph (pixel in Retro, SF
/// Symbol in Standard) and the word, so the state never depends on colour.
struct ServerLightView: View {
    let light: ServerLight
    let name: String

    var body: some View {
        Group {
            if light == .checking {
                HStack(spacing: 5) {
                    WorkingIndicator()
                    Text(LocalizedStringKey(light.titleKey)).foregroundStyle(.secondary)
                }
            } else {
                StatusLine(Self.tone(light.tone), Text(LocalizedStringKey(light.titleKey)))
            }
        }
        .themedText(.label)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(LocalizedStringKey(light.titleKey)))
    }

    static func tone(_ tone: ServerLight.Tone) -> StatusTone {
        switch tone {
        case .good: return .good
        case .problem: return .problem
        case .warning: return .warning
        case .off: return .off
        }
    }
}
