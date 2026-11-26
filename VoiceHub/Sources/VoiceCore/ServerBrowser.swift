#if canImport(Network)
import Foundation
import Network

/// Settings → Models → Add a server → Found on this network (#96, B1–B3):
/// `NWBrowser` for `_voicehub._tcp` while the form is open. Each server
/// found is resolved to a numeric address (IPv4 first) by opening a TCP
/// connection to it and closing it at once; nothing is sent. Being found
/// grants nothing: the pairing code still goes only to the server whose
/// `/health` `id` is the one in its TXT record.
///
/// The first browse makes macOS ask for Local Network access; Voice Hub
/// never automates that prompt. A refusal is `denied` (B3).
final class ServerBrowser: ServerBrowsing {
    /// `kDNSServiceErr_PolicyDenied`: Local Network access is off for this app.
    static let policyDenied: Int32 = -65570

    private let queue = DispatchQueue(label: "voicehub.server-browser")
    private var browser: NWBrowser?
    private var found: [String: FoundServer] = [:]
    private var resolvers: [String: NWConnection] = [:]
    private var state = ServerBrowseState.looking
    private var changed: (([FoundServer], ServerBrowseState) -> Void)?

    func start(_ changed: @escaping ([FoundServer], ServerBrowseState) -> Void) {
        queue.async { [self] in
            guard browser == nil else { return }
            self.changed = changed
            let parameters = NWParameters()
            parameters.includePeerToPeer = false
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: ServerDiscovery.serviceType, domain: nil),
                                    using: parameters)
            browser.stateUpdateHandler = { [weak self] update in self?.browserState(update) }
            browser.browseResultsChangedHandler = { [weak self] results, _ in self?.results(results) }
            self.browser = browser
            browser.start(queue: queue)
            publish()
        }
    }

    func stop() {
        queue.async { [self] in
            browser?.cancel()
            browser = nil
            resolvers.values.forEach { $0.cancel() }
            resolvers.removeAll()
            found.removeAll()
            changed = nil
        }
    }

    deinit {
        browser?.cancel()
        resolvers.values.forEach { $0.cancel() }
    }

    // MARK: Private (on `queue`)

    private func browserState(_ update: NWBrowser.State) {
        switch update {
        case .ready: state = .ready
        case .failed(let error), .waiting(let error):
            if case .dns(let code) = error, Int32(code) == Self.policyDenied { state = .denied } else { state = .failed }
        default: return
        }
        publish()
    }

    private func results(_ results: Set<NWBrowser.Result>) {
        var seen = Set<String>()
        for result in results {
            guard case .bonjour(let record) = result.metadata, case .service(let name, _, _, _) = result.endpoint,
                  var server = FoundServer.parse(txt: record.dictionary, serviceName: name) else { continue }
            seen.insert(server.serverID)
            if let known = found[server.serverID] {
                server.host = known.host
                server.port = known.port
            }
            found[server.serverID] = server
            if server.host == nil, resolvers[server.serverID] == nil { resolve(result.endpoint, id: server.serverID) }
        }
        for id in found.keys where !seen.contains(id) {
            found[id] = nil
            resolvers.removeValue(forKey: id)?.cancel()
        }
        if state == .looking { state = .ready }
        publish()
    }

    /// The service's numeric address: connect, read the remote end, close.
    private func resolve(_ endpoint: NWEndpoint, id: String) {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let connection = NWConnection(to: endpoint, using: parameters)
        resolvers[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] update in
            guard let self, let connection else { return }
            switch update {
            case .ready:
                if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                    let text = String("\(host)".split(separator: "%", maxSplits: 1).first ?? "")
                    if let address = ServerAddress.normalizedHost(text), self.found[id] != nil {
                        self.found[id]?.host = address
                        self.found[id]?.port = Int(port.rawValue)
                        self.publish()
                    }
                }
                connection.cancel()
                self.resolvers[id] = nil
            case .failed, .waiting:
                connection.cancel()
                self.resolvers[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func publish() {
        let list = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        changed?(list, state)
    }
}
#endif
