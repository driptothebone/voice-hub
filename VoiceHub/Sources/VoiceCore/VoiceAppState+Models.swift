#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import VoiceHubControl

/// The model download, repair or check that is running. One at a time.
struct ModelTaskStatus: Equatable {
    enum Operation: String { case download, repair, verify }
    /// What the bytes count: hashing an existing file, or downloading.
    enum Phase: String { case verify, download }

    let model: String
    let operation: Operation
    var phase: Phase
    var bytes: Int64
    var total: Int64

    var fraction: Double { total > 0 ? min(1, max(0, Double(bytes) / Double(total))) : 0 }

    var progressJSON: JSONValue {
        ["model": .string(model), "bytes": .int(bytes), "total": .int(total), "phase": .string(phase.rawValue)]
    }
}

/// Strict speech-to-text model selection (spec §6). Pure, so it is tested
/// without an app state.
enum STTModelSelection {
    /// `large-v3` (the default) is always selectable, even before it is
    /// downloaded; any other model only once it is installed.
    static func selectable(installed: [String]) -> [String] {
        [STTModel.largeV3.rawValue] + installed.filter { $0 != STTModel.largeV3.rawValue }
    }

    static func resolve(_ raw: String, installed: [String]) throws -> STTModel {
        let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = selectable(installed: installed)
        if let match = allowed.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
            return STTModel(rawValue: match)
        }
        let details: JSONValue = ["allowed": .array(allowed.map(JSONValue.string))]
        if let model = ManagedModel.model(wanted), model.engine == "whisper" {
            throw ControlError(.unavailable, "\(model.title) is not downloaded.",
                               hint: "voice-hub models download \(model.id)", details: details)
        }
        throw ControlError(.invalidArgument,
                           "Unknown speech-to-text model \(wanted.isEmpty ? "(empty)" : wanted). Allowed: \(allowed.joined(separator: ", ")).",
                           details: details)
    }
}

/// Whisper is usable when its saved switch is on and a model is installed.
/// Installing or removing a model never changes the switch itself.
enum WhisperAvailability {
    static func usable(switchOn: Bool, hasModel: Bool) -> Bool { switchOn && hasModel }
}

// MARK: - Removing model files safely

enum ModelRemovalError: Error, Equatable {
    case outsideRoot, readOnly, notFound, notAFile
}

/// Deletes a model file only inside the writable models folder. A symlink is
/// unlinked, never followed; leftover partial downloads go too.
enum ModelFileRemoval {
    /// Leftover partial downloads of `path`: `<name>.<random>.part` beside it
    /// (what model_bootstrap.py writes while downloading).
    static func partials(of path: String) -> [String] {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return entries.filter { $0.hasPrefix(name + ".") && $0.hasSuffix(".part") }
            .sorted().map { "\(folder)/\($0)" }
    }

    /// Why `path` may not be removed, or nil when it may: its folder (symlinks
    /// resolved) must be `root` or inside it (symlinks resolved), and writable.
    static func problem(removing path: String, root: String) -> ModelRemovalError? {
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !path.split(separator: "/").contains("..") else {
            return .outsideRoot
        }
        guard let realRoot = realPath(root) else { return .notFound }
        guard let realFolder = realPath((path as NSString).deletingLastPathComponent) else { return .notFound }
        guard realFolder == realRoot || realFolder.hasPrefix(realRoot + "/") else { return .outsideRoot }
        return access(realFolder, W_OK) == 0 ? nil : .readOnly
    }

    /// True when the file (or a link at its path) or a partial download exists.
    static func present(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || !partials(of: path).isEmpty
    }

    /// Removes the file and its partial downloads. Returns the bytes freed (a
    /// symlink frees nothing). Throws `.notFound` when there was nothing to remove.
    @discardableResult
    static func remove(_ path: String, root: String) throws -> Int64 {
        if let problem = problem(removing: path, root: root) { throw problem }
        var freed: Int64 = 0
        var removedAny = false
        func unlinkEntry(_ entry: String, mustBeFile: Bool) throws {
            var info = stat()
            guard lstat(entry, &info) == 0 else { return }
            switch info.st_mode & S_IFMT {
            case S_IFREG: freed += Int64(info.st_size)
            case S_IFLNK: break
            default:
                if mustBeFile { throw ModelRemovalError.notAFile }
                return
            }
            guard unlink(entry) == 0 else { throw ModelRemovalError.readOnly }
            removedAny = true
        }
        try unlinkEntry(path, mustBeFile: true)
        for partial in partials(of: path) { try unlinkEntry(partial, mustBeFile: false) }
        guard removedAny else { throw ModelRemovalError.notFound }
        return freed
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

// MARK: - models.list

/// Builds the `models.list` result from plain inputs, so its shape is tested
/// without an app state. Never includes file system paths.
struct ModelInventory {
    var whisperDirectory: String
    var kokoroDirectory: String
    var writableRoot: String
    var bundleRoot: String?
    var records: [String: ModelVerificationRecord]
    var selectedSTT: String
    var ttsEngine: TTSEngine
    var enabled: ModelEnabledState
    var piperInstalled: Bool
    var piperVoices: [String]
    var piperDirectory: String
    var task: ModelTaskStatus?

    func path(of asset: ModelAsset) -> String {
        ModelAssets.path(of: asset, whisperDirectory: whisperDirectory, kokoroDirectory: kokoroDirectory,
                         piperDirectory: "\(piperDirectory)/voices")
    }

    func isBundled(_ path: String) -> Bool {
        guard let bundleRoot else { return false }
        return path == bundleRoot || path.hasPrefix(bundleRoot + "/")
    }

    /// The app would read this model from inside its own bundle. No build
    /// ships models there any more (every model is a download into the models
    /// folder); this only guards a models folder pointed inside an app, which
    /// is read-only, so nothing can be downloaded, repaired or removed there.
    func readsFromApp(_ model: ManagedModel) -> Bool {
        model.assets.map(path(of:)).contains(where: isBundled)
    }

    /// The model's files really are inside the bundle (not merely expected there).
    func shipsInApp(_ model: ManagedModel) -> Bool {
        model.assets.map(path(of:)).contains { isBundled($0) && FileManager.default.fileExists(atPath: $0) }
    }

    func removable(_ paths: [String]) -> Bool {
        !paths.isEmpty && !paths.contains(where: isBundled)
            && paths.contains(where: ModelFileRemoval.present)
            && paths.allSatisfy { ModelFileRemoval.problem(removing: $0, root: writableRoot) == nil }
    }

    func installed(_ model: ManagedModel) -> Bool {
        switch model.engine {
        case "whisper": return ModelCatalog.resolveWhisperModel(model.id, directory: whisperDirectory) != nil
        case "kokoro": return model.assets.allSatisfy { ModelCatalog.usableModelFile(path(of: $0)) }
        default: return model.assets.allSatisfy { ModelCatalog.usableModelFile(path(of: $0), expectedBytes: $0.bytes) }
        }
    }

    /// Combined verification state of a model's files (see ModelVerificationRecord.status).
    func verification(_ model: ManagedModel) -> (verified: Bool?, at: String?) {
        guard !model.assets.isEmpty else { return (nil, nil) }
        let statuses = model.assets.map {
            ModelVerificationRecord.status(records[$0.id], current: ModelFileStamp.of(path(of: $0)))
        }
        if statuses.contains(false) { return (false, nil) }
        guard statuses.allSatisfy({ $0 == true }) else { return (nil, nil) }
        return (true, model.assets.compactMap { records[$0.id]?.verifiedAt }.min())
    }

    private static func size(_ paths: [String]) -> JSONValue {
        let stamps = paths.compactMap(ModelFileStamp.of)
        return stamps.isEmpty ? .null : .int(stamps.reduce(0) { $0 + $1.bytes })
    }

    private func engineEnabled(_ engine: String) -> Bool {
        switch engine {
        case "whisper": return enabled.whisper
        case "kokoro": return enabled.kokoro
        default: return enabled.piper
        }
    }

    func info(_ model: ManagedModel) -> JSONValue {
        let paths = model.assets.map(path(of:))
        let bundled: Bool
        let selected: Bool
        switch model.engine {
        case "whisper":
            bundled = shipsInApp(model)
            selected = selectedSTT == model.id
        case "kokoro":
            bundled = shipsInApp(model)
            selected = ttsEngine == .kokoro
        default:
            bundled = shipsInApp(model)
            selected = ttsEngine == .piper
        }
        let verification = verification(model)
        var object: [String: JSONValue] = [
            "id": .string(model.id), "engine": .string(model.engine), "kind": .string(model.kind),
            "title": .string(model.title), "default": .bool(model.isDefault), "optional": .bool(model.optional),
            "bundled": .bool(bundled), "installed": .bool(installed(model)),
            "verified": verification.verified.map(JSONValue.bool) ?? .null,
            "verified_at": .optional(verification.at),
            "bytes": model.expectedBytes.map { .int($0) } ?? .null,
            "size_on_disk": Self.size(paths),
            "selected": .bool(selected), "enabled": .bool(engineEnabled(model.engine)),
            // Every model is a download (unless its folder is read-only in an app).
            "downloadable": .bool(!model.assets.isEmpty && !readsFromApp(model)),
            "removable": .bool(removable(paths)),
        ]
        if model.engine == "piper" {
            object["voices"] = .array(piperVoices.map(JSONValue.string))
            object["runtime_available"] = .bool(piperInstalled)
        }
        return .object(object)
    }

    /// Installed Whisper models without pinned files (added by hand in a
    /// source setup): listed and removable, never downloadable or verifiable.
    func extraWhisperInfo() -> [JSONValue] {
        let pinned = Set(ManagedModel.all.map(\.id))
        return ModelCatalog.availableWhisperModels(directory: whisperDirectory)
            .filter { !pinned.contains($0.rawValue) }
            .map { model in
                let path = "\(whisperDirectory)/\(model.filename)"
                return .object([
                    "id": .string(model.rawValue), "engine": "whisper", "kind": "stt",
                    "title": .string(ManagedModel.whisperTitle(model.rawValue)),
                    "default": false, "optional": true, "bundled": .bool(isBundled(path)),
                    "installed": true, "verified": .null, "verified_at": .null, "bytes": .null,
                    "size_on_disk": Self.size([path]), "selected": .bool(selectedSTT == model.rawValue),
                    "enabled": .bool(enabled.whisper), "downloadable": false,
                    "removable": .bool(removable([path])),
                ])
            }
    }

    var installJSON: JSONValue {
        guard let task else {
            return ["running": false, "model": .null, "operation": .null, "phase": .null,
                    "bytes": .null, "total": .null]
        }
        return ["running": true, "model": .string(task.model), "operation": .string(task.operation.rawValue),
                "phase": .string(task.phase.rawValue), "bytes": .int(task.bytes), "total": .int(task.total)]
    }

    func json() -> JSONValue {
        let models = ManagedModel.all.filter { $0.engine == "whisper" }.map(info)
            + extraWhisperInfo() + ManagedModel.all.filter { $0.engine != "whisper" }.map(info)
        return ["models": .array(models), "install": installJSON, "selected_stt": .string(selectedSTT)]
    }
}

// MARK: - App state

extension VoiceAppState {
    // MARK: Listing and selection

    /// What `models.list` reports. Main thread.
    var modelInventory: ModelInventory {
        ModelInventory(
            whisperDirectory: Paths.whisperModelsDir, kokoroDirectory: Paths.kokoroModelsDir,
            writableRoot: Paths.modelsRoot, bundleRoot: Paths.bundleRoot,
            records: ModelVerificationStore().load(), selectedSTT: sttModel.rawValue, ttsEngine: ttsEngine,
            enabled: ModelEnabledState(whisper: whisperDesired, kokoro: kokoroLoaded, piper: piperLoaded),
            piperInstalled: piperAvailable, piperVoices: Services.availablePiperVoices(),
            piperDirectory: Paths.piperDir, task: modelTask)
    }

    /// `models.list` result JSON. Main thread.
    func modelsJSON() -> JSONValue {
        modelInventory.json()
    }

    /// Model ids `stt.model` accepts: large-v3 always, others once installed.
    var selectableSTTModelIDs: [String] {
        STTModelSelection.selectable(installed: ModelCatalog.availableWhisperModels().map(\.rawValue))
    }

    /// Strict STT model selection (spec §6): unknown or not-installed models
    /// throw a `ControlError`, except `large-v3` (the default). Main thread.
    func selectSTTModel(_ raw: String) throws {
        let model = try STTModelSelection.resolve(raw, installed: ModelCatalog.availableWhisperModels().map(\.rawValue))
        setSTTModel(model)
    }

    /// The Settings picker: installed models, plus the selection when it is not
    /// downloaded (it stays selected; nothing switches it silently).
    var sttModelChoices: [STTModel] {
        availableSTTModels.contains(sttModel) ? availableSTTModels : [sttModel] + availableSTTModels
    }

    var selectedSTTModelInstalled: Bool {
        ModelCatalog.resolveWhisperModel(sttModel.rawValue) != nil
    }

    func sttModelLabel(_ model: STTModel) -> String {
        model == sttModel && !selectedSTTModelInstalled
            ? L("%@ (not downloaded)", model.displayName) : model.displayName
    }

    /// Why dictation cannot use the selected model, as a next step; nil when it can.
    var sttModelProblem: String? {
        guard !selectedSTTModelInstalled else { return nil }
        return L("%@ isn't downloaded. Download it in Settings → Models, or choose another model in Settings → Speech to Text.",
                 ManagedModel.whisperTitle(sttModel.rawValue))
    }

    /// Cheap enough for a view body: file checks only.
    func isModelInstalled(_ id: String) -> Bool {
        guard let model = ManagedModel.model(id) else { return false }
        switch model.engine {
        case "whisper": return ModelCatalog.resolveWhisperModel(model.id) != nil
        case "kokoro": return model.assets.allSatisfy { ModelCatalog.usableModelFile(ModelAssets.path(of: $0)) }
        default: return model.assets.allSatisfy { ModelCatalog.usableModelFile(ModelAssets.path(of: $0), expectedBytes: $0.bytes) }
        }
    }

    // MARK: Download, repair, verify

    /// Settings → Models buttons.
    func installWhisperLargeV3() { startModelTask(ManagedModel.largeV3.id, operation: .download) }
    func downloadModel(_ id: String) { startModelTask(id, operation: .download) }
    func repairModel(_ id: String) { startModelTask(id, operation: .repair) }
    func verifyModel(_ id: String) { startModelTask(id, operation: .verify) }
    func cancelModelTask() { modelTaskHandle?.cancel() }

    /// Starts a download, repair or check of one model. Returns the reason when
    /// it cannot start (and then never calls `completion`). Progress and the
    /// completion arrive on the main thread; the work keeps going when nobody
    /// listens any more (a control client that disconnected).
    @discardableResult
    func startModelTask(_ rawID: String, operation: ModelTaskStatus.Operation,
                        onProgress: ((ModelTaskStatus) -> Void)? = nil,
                        completion: ((Result<JSONValue, ControlError>) -> Void)? = nil) -> ControlError? {
        guard let model = ManagedModel.model(rawID) else {
            if ModelCatalog.resolveWhisperModel(rawID) != nil {
                return ControlError(.unavailable, "Voice Hub has no pinned download or checksum for \(rawID).")
            }
            return Self.unknownModel(rawID)
        }
        if let task = modelTask {
            return ControlError(.busy, "\(ManagedModel.model(task.model)?.title ?? task.model) is being \(task.phase == .verify ? "checked" : "downloaded").",
                                hint: "Wait for it to finish, then run the command again.")
        }
        guard !model.assets.isEmpty else {
            return ControlError(.unavailable, "No pinned assets are available for \(model.title).")
        }
        let inventory = modelInventory
        let paths = model.assets.map(inventory.path(of:))
        // Say why in Settings too, so the button never silently does nothing.
        if operation != .verify, inventory.readsFromApp(model) {
            if inventory.shipsInApp(model) {
                modelMessages[model.id] = L("%@ ships inside the app, so it can't be downloaded or repaired.", model.title)
                return ControlError(.unavailable, "\(model.title) ships inside the app, so it cannot be downloaded or repaired.",
                                    hint: "voice-hub models verify \(model.id)")
            }
            modelMessages[model.id] = L("This copy of Voice Hub reads its models from inside the app, so it can't download %@.",
                                        model.title)
            return ControlError(.unavailable,
                                "This copy of Voice Hub reads its models from inside the app, so it cannot download \(model.title).")
        }
        let exact = zip(model.assets, paths).allSatisfy { ModelFileStamp.of($1)?.bytes == $0.bytes }
        if operation == .download, exact, inventory.verification(model).verified == true {
            modelMessages[model.id] = L("%@ is ready.", model.title)
            DispatchQueue.main.async { completion?(.success(["model": .string(model.id), "outcome": "verified_existing"])) }
            return nil
        }
        var installer: (python: String, script: String, manifest: String)?
        if operation != .verify {
            guard let python = ModelInstaller.pythonExecutable(),
                  let script = Paths.modelBootstrap, let manifest = Paths.modelManifest else {
                modelMessages[model.id] = L("Model installer is unavailable in this build.")
                return ControlError(.unavailable, "The model installer is not available in this build.",
                                    hint: "From a source checkout run: ./scripts/bootstrap-models.sh --asset \(model.assets[0].id)")
            }
            installer = (python, script, manifest)
        }

        // Check existing files first (with progress) whenever they have the
        // right size: a sound model needs no download.
        let checkFirst = operation == .verify || exact
        let handle = ModelTaskHandle()
        let total = model.expectedBytes ?? 0
        modelTaskHandle = handle
        modelTask = ModelTaskStatus(model: model.id, operation: operation,
                                    phase: checkFirst ? .verify : .download, bytes: 0, total: total)
        modelMessages[model.id] = checkFirst ? L("Checking %@…", model.title)
                                             : L("Downloading and verifying %@…", model.title)
        logDiagnostic("Model \(operation.rawValue) started: \(model.id)")
        let hadWhisperModel = whisperModelInstalled

        let report: (ModelTaskStatus.Phase, Int64) -> Void = { [weak self] phase, bytes in
            guard let self, var task = self.modelTask, task.model == model.id else { return }
            task.phase = phase
            task.bytes = min(total, max(0, bytes))
            self.modelTask = task
            onProgress?(task)
        }
        let finish: (Result<JSONValue, ControlError>) -> Void = { [weak self] result in
            guard let self else { return }
            self.modelTask = nil
            self.modelTaskHandle = nil
            switch result {
            case .success: self.logDiagnostic("Model \(operation.rawValue) finished: \(model.id)")
            case .failure(let error): self.logDiagnostic("Model \(operation.rawValue) failed: \(model.id): \(error.message)")
            }
            completion?(result)
        }
        let download: () -> Void = { [weak self] in
            guard let self else { return }
            guard let installer else {   // a verify never downloads
                finish(.failure(ControlError(.internalError, "No installer for \(model.title).")))
                return
            }
            self.modelMessages[model.id] = L("Downloading and verifying %@…", model.title)
            report(.download, 0)
            self.runModelInstaller(model, installer: installer, handle: handle, hadWhisperModel: hadWhisperModel,
                                   report: { report(.download, $0) }, finish: finish)
        }

        guard checkFirst else { download(); return nil }
        verifyModelFiles(model, paths: paths, handle: handle, report: { report(.verify, $0) }) { [weak self] results in
            guard let self else { return }
            let failure = results.compactMap { result -> ModelVerifyFailure? in
                if case .failure(let failure) = result { return failure } else { return nil }
            }.first
            switch (operation, failure) {
            case (_, .cancelled?):
                self.modelMessages[model.id] = L("Cancelled")
                finish(.failure(ControlError(.failed, ModelVerifyFailure.cancelled.message(title: model.title))))
            case (.verify, let failure?):
                self.modelMessages[model.id] = failure.localized(title: model.title)
                finish(.failure(ControlError(.failed, failure.message(title: model.title),
                                             hint: "voice-hub models repair \(model.id)")))
            case (.verify, nil):
                self.modelMessages[model.id] = L("%@ verified.", model.title)
                let digests: [JSONValue] = model.assets.map { ["id": .string($0.id), "sha256": .string($0.sha256)] }
                finish(.success(["model": .string(model.id), "verified": true,
                                 "sha256": model.assets.count == 1 ? .string(model.assets[0].sha256) : .null,
                                 "assets": .array(digests)]))
            case (_, nil):
                self.didInstallModelFiles(model, hadWhisperModel: hadWhisperModel)
                self.modelMessages[model.id] = L("%@ is ready.", model.title)
                finish(.success(["model": .string(model.id), "outcome": "verified_existing"]))
            case (_, .some):
                download()   // damaged or changed: fetch a fresh verified copy
            }
        }
        return nil
    }

    /// Hashes each file off the main thread, records the outcome, then calls
    /// `done` on the main thread with one result per asset.
    private func verifyModelFiles(_ model: ManagedModel, paths: [String], handle: ModelTaskHandle,
                                  report: @escaping (Int64) -> Void,
                                  done: @escaping ([Result<ModelFileStamp, ModelVerifyFailure>]) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            var results: [Result<ModelFileStamp, ModelVerifyFailure>] = []
            var base: Int64 = 0
            for (asset, path) in zip(model.assets, paths) {
                let offset = base
                let result = ModelVerifier.verify(asset, at: path, progress: { read, _ in
                    DispatchQueue.main.async { report(offset + read) }
                }, isCancelled: { handle.isCancelled })
                results.append(result)
                base += asset.bytes
                if case .failure(.cancelled) = result { break }
            }
            DispatchQueue.main.async {
                let store = ModelVerificationStore()
                for (index, result) in results.enumerated() {
                    let asset = model.assets[index]
                    switch result {
                    case .success(let stamp): store.record(.passed(stamp, sha256: asset.sha256), for: asset.id)
                    // Nothing was checked: a never-downloaded model stays "never checked".
                    case .failure(.cancelled), .failure(.missing): break
                    case .failure: store.record(.failed(ModelFileStamp.of(paths[index])), for: asset.id)
                    }
                }
                done(results)
            }
        }
    }

    private func runModelInstaller(_ model: ManagedModel, installer: (python: String, script: String, manifest: String),
                                   handle: ModelTaskHandle, hadWhisperModel: Bool,
                                   report: @escaping (Int64) -> Void,
                                   finish: @escaping (Result<JSONValue, ControlError>) -> Void) {
        let assets = model.assets
        ModelInstaller.install(
            assetIDs: assets.map(\.id), python: installer.python, script: installer.script,
            manifest: installer.manifest, modelsRoot: Paths.modelsRoot, handle: handle,
            progress: { progress in
                guard let index = assets.firstIndex(where: { $0.id == progress.assetID }) else { return }
                report(assets[..<index].reduce(0) { $0 + $1.bytes } + progress.copiedBytes)
            },
            completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let outcomes):
                    // The installer checked size and SHA-256 before activating
                    // each file; remember that against the file as it is now.
                    let store = ModelVerificationStore()
                    for asset in assets {
                        if let stamp = ModelFileStamp.of(ModelAssets.path(of: asset)), stamp.bytes == asset.bytes {
                            store.record(.passed(stamp, sha256: asset.sha256), for: asset.id)
                        }
                    }
                    self.didInstallModelFiles(model, hadWhisperModel: hadWhisperModel)
                    guard self.isModelInstalled(model.id) else {
                        self.modelMessages[model.id] = L("Download finished, but model verification failed.")
                        finish(.failure(ControlError(.failed, "\(model.title) was downloaded, but Voice Hub cannot find it where it reads models.",
                                                     hint: "voice-hub doctor")))
                        return
                    }
                    self.modelMessages[model.id] = L("%@ is ready.", model.title)
                    let downloaded = outcomes.values.contains(.downloaded)
                    finish(.success(["model": .string(model.id),
                                     "outcome": downloaded ? "downloaded" : "verified_existing"]))
                case .failure(.cancelled):
                    self.modelMessages[model.id] = L("Cancelled")
                    finish(.failure(ControlError(.failed, "The download of \(model.title) was cancelled.")))
                case .failure(let failure):
                    let reason = failure.localizedDescription
                    self.modelMessages[model.id] = model.engine == "whisper"
                        ? L("Whisper installation failed: %@", reason)
                        : L("%@ installation failed: %@", model.title, reason)
                    // Control results never carry file system paths (an OSError
                    // from Python names the file it failed on).
                    let plain = reason
                        .replacingOccurrences(of: Paths.modelsRoot, with: "<models folder>")
                        .replacingOccurrences(of: Paths.home, with: "~")
                    finish(.failure(ControlError(.failed, "Could not install \(model.title): \(plain)",
                                                 hint: "Check the network connection and free disk space, then run: voice-hub models repair \(model.id)")))
                }
            })
    }

    /// After model files were installed: rescan. A switched-on Whisper becomes
    /// usable; one switched off stays off. One path for the installer and for
    /// scenario tests.
    func didInstallModelFiles(_ model: ManagedModel, hadWhisperModel: Bool) {
        refreshModelCatalog()
    }

    // MARK: Remove

    /// True while dictation records or transcribes, or the HTTP API has speech
    /// work queued or running (a queued job may be Whisper's).
    var whisperWorkActive: Bool {
        sttState != .idle || activeJobCount > 0 || serverJobsActive(engine: "whisper")
    }

    private var kokoroWorkActive: Bool {
        playbackState != .idle || auditioning || serverJobsActive(engine: "kokoro")
    }

    private func serverJobsActive(engine: String) -> Bool {
        let summary = serverJobSummary
        let running = (summary["running"] as? [String: Int])?[engine] ?? 0
        return running > 0 || (summary["pending"] as? Int ?? 0) > 0
    }

    /// `models.remove`: deletes a downloaded model's files from the writable
    /// models folder. Never a bundled file, never the target of a symlink.
    /// The STT selection does not change. Main thread.
    func removeModel(_ rawID: String) -> Result<JSONValue, ControlError> {
        let title: String
        let engine: String
        let assets: [ModelAsset]
        let paths: [String]
        let id: String
        if let model = ManagedModel.model(rawID) {
            guard !model.assets.isEmpty else {
                return .failure(ControlError(.unavailable, "Piper voices are installed separately, not by Voice Hub, so Voice Hub does not remove them."))
            }
            (id, title, engine, assets) = (model.id, model.title, model.engine, model.assets)
            paths = assets.map { ModelAssets.path(of: $0) }
        } else if let model = ModelCatalog.resolveWhisperModel(rawID) {
            (id, title, engine, assets) = (model.rawValue, ManagedModel.whisperTitle(model.rawValue), "whisper", [])
            paths = ["\(Paths.whisperModelsDir)/\(model.filename)"]
        } else {
            return .failure(Self.unknownModel(rawID))
        }
        // Lasting reasons first, so a caller is never told "busy" (and waits)
        // for a removal that can never happen.
        guard paths.contains(where: ModelFileRemoval.present) else {
            return .failure(ControlError(.notFound, "\(title) is not installed."))
        }
        let inventory = modelInventory
        if paths.contains(where: inventory.isBundled) {
            return .failure(ControlError(.unavailable, "\(title) ships inside the app and cannot be removed."))
        }
        let root = Paths.modelsRoot
        for path in paths {
            switch ModelFileRemoval.problem(removing: path, root: root) {
            case .outsideRoot?:
                return .failure(ControlError(.unavailable, "\(title) is outside Voice Hub's models folder, so Voice Hub leaves it alone."))
            case .readOnly?:
                return .failure(ControlError(.unavailable, "\(title) is in a read-only folder."))
            default: continue
            }
        }
        if modelTask != nil {
            return .failure(ControlError(.busy, "A model download or check is running.", hint: "Wait for it to finish."))
        }
        if engine == "whisper", whisperWorkActive {
            return .failure(ControlError(.busy, "Speech to text is in use (dictation or an API request).",
                                         hint: "Wait for it to finish, then run the command again."))
        }
        if ["kokoro", "piper"].contains(engine), (kokoroWorkActive || serverJobsActive(engine: engine)) {
            return .failure(ControlError(.busy, "Kokoro is speaking or busy.", hint: "Wait for it to finish."))
        }

        let wasWhisperOn = whisperLoaded
        var freed: Int64 = 0
        var failure: ModelRemovalError?
        for path in paths {
            do { freed += try ModelFileRemoval.remove(path, root: root) }
            catch ModelRemovalError.notFound { continue }
            catch { failure = error as? ModelRemovalError ?? .readOnly; break }
        }
        let store = ModelVerificationStore()
        for asset in assets { store.remove(asset.id) }
        refreshModelCatalog()
        // The last Whisper model is gone: its shortcut goes quiet, as when
        // Whisper is switched off. The saved switch stays on for a reinstall.
        if wasWhisperOn, !whisperLoaded { unregisterHotkey() }
        if let failure {
            logDiagnostic("Model remove failed: \(id): \(failure)")
            return .failure(ControlError(.failed, "Could not remove every file of \(title)."))
        }
        modelMessages[id] = L("%@ was removed.", title)
        logDiagnostic("Model removed: \(id) (\(freed) bytes)")
        return .success(["model": .string(id), "removed": true, "freed_bytes": .int(freed),
                         "selection": .string(sttModel.rawValue)])
    }

    // MARK: Engines on/off

    /// `models.enable`. Turning an engine on needs its model. Main thread.
    func setEngineEnabled(_ rawEngine: String, enabled: Bool) throws -> JSONValue {
        let engine = rawEngine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch engine {
        case "whisper":
            if !enabled, hasCancellableDictation { throw Self.whisperOffWouldDiscardDictation }
            if enabled, !whisperModelInstalled {
                throw ControlError(.unavailable, "No Whisper model is downloaded.",
                                   hint: "voice-hub models download large-v3")
            }
            setModelEnabled(whisper: enabled)
            return ["engine": "whisper", "enabled": .bool(whisperDesired), "ready": .bool(whisperReady)]
        case "kokoro":
            if enabled, !ModelCatalog.kokoroAvailable() {
                throw ControlError(.unavailable, "Kokoro is not installed.", hint: "voice-hub models download kokoro")
            }
            setModelEnabled(kokoro: enabled)
            return ["engine": "kokoro", "enabled": .bool(kokoroLoaded)]
        case "piper":
            if enabled, !piperAvailable {
                throw ControlError(.unavailable, "Piper is not installed.",
                                   hint: "voice-hub models download piper; source builds also need VOICEHUB_PIPER_PYTHON.")
            }
            setModelEnabled(piper: enabled)
            return ["engine": "piper", "enabled": .bool(piperLoaded)]
        default:
            throw ControlError(.invalidArgument, "Unknown engine \(rawEngine). Use whisper, kokoro or piper.",
                               details: ["allowed": ["whisper", "kokoro", "piper"]])
        }
    }

    static func unknownModel(_ id: String) -> ControlError {
        ControlError(.notFound, "Unknown model \(id.isEmpty ? "(empty)" : id).",
                     hint: "voice-hub models list",
                     details: ["available": .array(ManagedModel.ids.map(JSONValue.string))])
    }
}
