import Foundation
import Network

/// Discovers active Quick Share receivers, retaining full Bonjour endpoints for sending.
final class QuickShareScanner: @unchecked Sendable {
    struct DiscoveredEntry {
        let result: NWBrowser.Result?
        let endpoint: NWEndpoint
        let peer: QuickSharePeer
    }

    private struct ProbeTarget {
        let address: IPv4Address
        let interface: NWInterface?
        let interfaceNames: [String]
    }

    private let queue = DispatchQueue(label: "com.androidfilesync.quickshare.scanner", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var browser: NWBrowser?
    private var entries: [String: DiscoveredEntry] = [:]
    private var results: [String: NWBrowser.Result] = [:]
    private var advertisements: [QuickShareDiscoverySnapshot.Advertisement] = []
    private var snapshot = QuickShareDiscoverySnapshot()
    private var excludedEndpointIDs: Set<String> = []
    private var activeQRSession: QuickShareQRSession?
    private var allowHiddenQRReceivers = false
    private var isBrowsing = false
    private var probeTimer: DispatchSourceTimer?
    private var probeTargets: [String: ProbeTarget] = [:]
    private var probeStates: [String: QuickShareReceiverAvailability] = [:]
    private var probeJobs: [String: QuickShareReceiverProbe] = [:]
    private var probeLastStarted: [String: TimeInterval] = [:]
    private var diagnosticAdvertisements: [String: String] = [:]
    private var diagnosticPeerIDs: Set<String> = []

    private let onPeersChanged: @Sendable ([QuickSharePeer]) -> Void
    private let onStateChanged: @Sendable (Bool, String?) -> Void
    private let onQRMatch: @Sendable (QuickSharePeer, UUID) -> Void
    private let onDiagnostic: @Sendable (String) -> Void
    private let diagnostics: QuickShareDiagnostics

    init(
        diagnostics: QuickShareDiagnostics = QuickShareDiagnostics(),
        onPeersChanged: @escaping @Sendable ([QuickSharePeer]) -> Void,
        onStateChanged: @escaping @Sendable (Bool, String?) -> Void,
        onQRMatch: @escaping @Sendable (QuickSharePeer, UUID) -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.onPeersChanged = onPeersChanged
        self.onStateChanged = onStateChanged
        self.onQRMatch = onQRMatch
        self.onDiagnostic = onDiagnostic
        self.diagnostics = diagnostics
        queue.setSpecific(key: queueKey, value: true)
    }

    private func diagnostic(_ message: @autoclosure () -> String) {
        diagnostics.log(message(), to: onDiagnostic)
    }

    func setExcludedEndpointID(_ endpointID: String?) {
        queue.async { [self] in
            excludedEndpointIDs = endpointID.map { [$0] } ?? []
            publishCurrentSnapshot()
        }
    }

    func setQRSession(_ session: QuickShareQRSession?, allowHidden: Bool) {
        queue.async { [self] in
            activeQRSession = session
            allowHiddenQRReceivers = allowHidden
            publishCurrentSnapshot()
        }
    }

    func start() {
        queue.async { [self] in
            guard !isBrowsing else { return }
            diagnostic("scanner starting Bonjour type=\(QuickShareEndpointInfo.serviceType)")
            if let problem = QuickShareDiscoverySupport.configurationError(in: Bundle.main.infoDictionary ?? [:]) {
                diagnostic("scanner configuration failed: \(problem)")
                onStateChanged(false, problem)
                return
            }
            isBrowsing = true
            clearResults()
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: QuickShareEndpointInfo.serviceType, domain: nil), using: .tcp
            )
            self.browser = browser
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                guard let self, let browser else { return }
                dispatchPrecondition(condition: .onQueue(self.queue))
                guard self.browser === browser else { return }
                self.diagnostic("scanner browser state=\(QuickShareDiagnostics.stateSummary(state))")
                switch state {
                case .ready:
                    self.onStateChanged(true, nil)
                    self.applyResults(browser.browseResults)
                case .waiting(let error):
                    self.clearResults()
                    self.onStateChanged(false, QuickShareDiscoverySupport.message(for: error))
                case .failed(let error):
                    self.isBrowsing = false
                    browser.stateUpdateHandler = nil
                    browser.browseResultsChangedHandler = nil
                    browser.cancel()
                    self.browser = nil
                    self.clearResults()
                    self.onStateChanged(false, QuickShareDiscoverySupport.message(for: error))
                case .cancelled:
                    self.isBrowsing = false
                    self.clearResults()
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self, weak browser] allResults, _ in
                guard let self, let browser else { return }
                dispatchPrecondition(condition: .onQueue(self.queue))
                guard self.browser === browser, self.isBrowsing, browser.state == .ready else { return }
                // The full snapshot is authoritative even when a service still
                // has a cached PTR but its usable TXT metadata has disappeared.
                self.applyResults(allResults)
            }
            startProbeTimer()
            browser.start(queue: queue)
            onStateChanged(true, nil)
        }
    }

    func stop() {
        queue.async { [self] in
            guard isBrowsing || browser != nil else { return }
            diagnostic("scanner stopping")
            isBrowsing = false
            browser?.stateUpdateHandler = nil
            browser?.browseResultsChangedHandler = nil
            browser?.cancel()
            browser = nil
            clearResults()
            onStateChanged(false, nil)
        }
    }

    func resolvedResult(forPeerID id: String) -> NWBrowser.Result? {
        if DispatchQueue.getSpecific(key: queueKey) == true { return entries[id]?.result }
        return queue.sync { entries[id]?.result }
    }

    func resolvedEntry(forPeerID id: String) -> DiscoveredEntry? {
        if DispatchQueue.getSpecific(key: queueKey) == true { return entries[id] }
        return queue.sync { entries[id] }
    }

    func receiverFailed(forPeerID id: String) {
        queue.async { [self] in
            guard entries[id] != nil, let key = probeKey(for: id) else { return }
            probeStates[key, default: QuickShareReceiverAvailability()].failedConnection()
            diagnostic("scanner receiver unavailable peer=\(diagnostics.identifier(id)) probeTarget=\(diagnostics.identifier(key)); hiding after connection failure")
            publishCurrentSnapshot()
        }
    }

    func logDiagnosticSnapshot() {
        queue.async { [self] in
            guard diagnostics.isEnabled else { return }
            diagnostic("scanner snapshot browsing=\(isBrowsing) browserState=\(browser.map { QuickShareDiagnostics.stateSummary($0.state) } ?? "none") advertisements=\(advertisements.count) selectablePeers=\(entries.count) excludedEndpoints=\(excludedEndpointIDs.count) qrActive=\(activeQRSession != nil) allowHiddenQR=\(allowHiddenQRReceivers) probeTargets=\(probeTargets.keys.map { diagnostics.identifier($0) }.sorted())")
            for advertisement in advertisements { diagnostic(advertisementDiagnostic(advertisement)) }
        }
    }

    private func advertisementDiagnostic(_ advertisement: QuickShareDiscoverySnapshot.Advertisement) -> String {
        let info = advertisement.endpointInfo
        let metadata: String
        if let info {
            metadata = "version=\(info.version) hidden=\(info.isHidden) deviceType=\(info.deviceType) vendor=\(String(describing: info.vendorID)) namePresent=\(info.name?.isEmpty == false) qrDataPresent=\(info.qrCodeData != nil)"
        } else {
            metadata = "endpointInfo=\(advertisement.txt?["n"] == nil ? "missing" : "invalid")"
        }
        let address = advertisement.txt?["IPv4"].map { diagnostics.identifier($0) } ?? "absent"
        return "scanner advertisement service=\(diagnostics.identifier(advertisement.serviceName)) localDomain=\(advertisement.canonicalDomain == "local.") interfaceCount=\(advertisement.interfaceNames.count) endpointIDValid=\(advertisement.endpointID != nil) IPv4=\(address) \(metadata)"
    }

    private func applyResults(_ allResults: Set<NWBrowser.Result>) {
        diagnostic("scanner Bonjour results=\(allResults.count)")
        var currentAdvertisements: [String: QuickShareDiscoverySnapshot.Advertisement] = [:]
        var currentResults: [String: NWBrowser.Result] = [:]
        var currentDiagnostics: [String: String] = [:]
        for result in allResults {
            guard result.interfaces.isEmpty || !result.interfaces.allSatisfy({ $0.type == .loopback }),
                  case let .service(name, _, domain, _) = result.endpoint else { continue }
            let txt: [String: String]?
            if case .bonjour(let record) = result.metadata { txt = record.dictionary } else { txt = nil }
            let advertisement = QuickShareDiscoverySnapshot.Advertisement(
                serviceName: name, domain: domain,
                interfaceNames: result.interfaces.map(\.name), txt: txt
            )
            let diagnosticKey = "\(name)|\(domain)|\(advertisement.interfaceNames.sorted())"
            if diagnostics.isEnabled {
                let summary = advertisementDiagnostic(advertisement)
                currentDiagnostics[diagnosticKey] = summary
                if diagnosticAdvertisements[diagnosticKey] != summary { diagnostic(summary) }
            }
            guard let key = advertisement.key else { continue }
            // Multiple interfaces can report one service. Prefer usable TXT
            // data if one interface has it and another has only a cached PTR.
            if currentAdvertisements[key]?.endpointInfo != nil && advertisement.endpointInfo == nil { continue }
            currentAdvertisements[key] = advertisement
            currentResults[key] = result
        }
        for key in diagnosticAdvertisements.keys.sorted() where currentDiagnostics[key] == nil {
            diagnostic("scanner advertisement removed service=\(diagnostics.identifier(key))")
        }
        diagnosticAdvertisements = currentDiagnostics
        advertisements = Array(currentAdvertisements.values)
        results = currentResults
        updateProbeTargets()
        publishCurrentSnapshot()
        probeReceivers()
    }

    private func publishCurrentSnapshot() {
        var current = advertisements.filter {
            guard let key = probeKey(for: $0), probeStates[key]?.services != nil else { return true }
            return false
        }
        var endpoints: [String: NWEndpoint] = [:]
        for (key, state) in probeStates {
            guard let services = state.services, let target = probeTargets[key] else { continue }
            for service in services {
                var txt = service.txt
                txt["IPv4"] = target.address.debugDescription
                let advertisement = QuickShareDiscoverySnapshot.Advertisement(
                    serviceName: service.name, domain: "local.", interfaceNames: target.interfaceNames, txt: txt
                )
                guard let peerID = advertisement.key else { continue }
                current.append(advertisement)
                guard let port = NWEndpoint.Port(rawValue: service.port) else { continue }
                let scopedAddress = IPv4Address(target.address.rawValue, target.interface) ?? target.address
                endpoints[peerID] = .hostPort(host: .ipv4(scopedAddress), port: port)
            }
        }
        let peers = snapshot.reconcile(
            current, excluding: excludedEndpointIDs,
            qrSession: activeQRSession, allowHiddenQRReceivers: allowHiddenQRReceivers
        )
        entries = Dictionary(uniqueKeysWithValues: peers.compactMap { peer in
            guard let endpoint = endpoints[peer.id] ?? results[peer.id]?.endpoint else { return nil }
            return (peer.id, DiscoveredEntry(result: results[peer.id], endpoint: endpoint, peer: peer))
        })
        let peerIDs = Set(entries.keys)
        if peerIDs != diagnosticPeerIDs {
            diagnostic("scanner selectable receivers=\(peerIDs.map { diagnostics.identifier($0) }.sorted()) advertisements=\(advertisements.count)")
            diagnosticPeerIDs = peerIDs
        }
        onPeersChanged(peers)
        // Install every selected endpoint before invoking reentrant QR lookup.
        if let generation = activeQRSession?.generation,
           let peer = peers.first(where: \.matchedByQRToken) {
            onQRMatch(peer, generation)
        }
    }

    private func clearResults() {
        probeTimer?.cancel()
        probeTimer = nil
        for probe in probeJobs.values { probe.cancel() }
        probeJobs.removeAll()
        probeStates.removeAll()
        probeTargets.removeAll()
        probeLastStarted.removeAll()
        entries.removeAll()
        results.removeAll()
        advertisements.removeAll()
        diagnosticAdvertisements.removeAll()
        diagnosticPeerIDs.removeAll()
        onPeersChanged([])
        // Keep first-observation order across a browser refresh. The next full
        // snapshot prunes history for services that have actually disappeared.
    }

    private func probeKey(for id: String) -> String? {
        if let advertisement = advertisements.first(where: { $0.key == id }) { return probeKey(for: advertisement) }
        return probeStates.first { key, state in
            state.services?.contains { service in
                let target = probeTargets[key]
                let advertisement = QuickShareDiscoverySnapshot.Advertisement(
                    serviceName: service.name, domain: "local.", interfaceNames: target?.interfaceNames ?? [], txt: service.txt
                )
                return advertisement.key == id
            } == true
        }?.key
    }

    private func probeKey(for advertisement: QuickShareDiscoverySnapshot.Advertisement) -> String? {
        guard advertisement.canonicalDomain == "local.",
              let value = advertisement.txt?["IPv4"], let address = IPv4Address(value),
              !address.isLoopback, !address.isMulticast, address != .any, address != .broadcast,
              !advertisement.interfaceNames.isEmpty else { return nil }
        return address.debugDescription + "|" + Set(advertisement.interfaceNames).sorted().joined(separator: ",")
    }

    private func updateProbeTargets() {
        var targets: [String: ProbeTarget] = [:]
        for advertisement in advertisements {
            guard let endpointID = advertisement.endpointID, !excludedEndpointIDs.contains(endpointID),
                  advertisement.endpointInfo != nil, let key = probeKey(for: advertisement),
                  let value = advertisement.txt?["IPv4"], let address = IPv4Address(value),
                  let id = advertisement.key else { continue }
            targets[key] = ProbeTarget(address: address, interface: results[id]?.interfaces.first,
                                       interfaceNames: advertisement.interfaceNames)
        }
        for key in Array(probeJobs.keys) where targets[key] == nil { probeJobs.removeValue(forKey: key)?.cancel() }
        probeStates = probeStates.filter { targets[$0.key] != nil }
        probeTargets = targets
    }

    private func startProbeTimer() {
        guard probeTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in self?.probeReceivers() }
        probeTimer = timer
        timer.resume()
    }

    private func probeReceivers() {
        guard isBrowsing, browser?.state == .ready else { return }
        startProbeTimer()
        let now = ProcessInfo.processInfo.systemUptime
        let keys = probeTargets.keys.sorted { (probeLastStarted[$0] ?? 0) < (probeLastStarted[$1] ?? 0) }
        for key in keys where probeJobs.count < 4 && now - (probeLastStarted[key] ?? 0) >= 2.5 {
            guard probeJobs[key] == nil, let target = probeTargets[key] else { continue }
            probeLastStarted[key] = now
            let probe = QuickShareReceiverProbe(address: target.address, interface: target.interface, queue: queue) { [weak self] services in
                guard let self, self.isBrowsing, self.probeTargets[key] != nil else { return }
                self.probeJobs.removeValue(forKey: key)
                let previous = self.probeStates[key]?.services
                self.probeStates[key, default: QuickShareReceiverAvailability()].received(services)
                let current = self.probeStates[key]?.services
                if previous != current {
                    if let current, !current.isEmpty {
                        self.diagnostic("scanner fresh DNS target=\(self.diagnostics.identifier(key)) activeServices=\(current.count) ports=\(current.map(\.port))")
                    } else if current != nil {
                        self.diagnostic("scanner fresh DNS target=\(self.diagnostics.identifier(key)) unavailable; hiding cached entries")
                    }
                }
                self.publishCurrentSnapshot()
            }
            probeJobs[key] = probe
            probe.start()
        }
    }
}
