import Foundation

struct NetworkServerState: Codable {
    var enabled: Bool
    var updatedAt: TimeInterval
    var source: String
}

enum NetworkServerStateStore {
    static let defaultEnabled = false

    static func loadEffective(defaults: UserDefaults = .standard) -> Bool {
        if let shared = loadShared() { return shared.enabled }
        if let saved = defaults.object(forKey: "server.enabled") as? Bool { return saved }
        return defaultEnabled
    }

    static func loadShared() -> NetworkServerState? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Paths.networkServerStateFile)) else {
            return nil
        }
        return try? JSONDecoder().decode(NetworkServerState.self, from: data)
    }

    static func save(_ enabled: Bool, source: String, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: "server.enabled")
        try? FileManager.default.createDirectory(
            atPath: Paths.appSupportDir,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let state = NetworkServerState(
            enabled: enabled,
            updatedAt: Date().timeIntervalSince1970,
            source: source
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: URL(fileURLWithPath: Paths.networkServerStateFile), options: .atomic)
    }

    static func fileSignature() -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: Paths.networkServerStateFile) else {
            return "missing"
        }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = attrs[.size] as? UInt64 ?? 0
        return "\(modified):\(size)"
    }
}
