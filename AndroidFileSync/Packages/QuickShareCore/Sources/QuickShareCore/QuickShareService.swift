import Foundation
import Network

/// Stateful core coordinator owning discovery, QR sessions, file staging, and active transfer sessions.
public final class QuickShareService: @unchecked Sendable {
    private let lock = NSLock()
    private let configuration: QuickShareConfiguration
    private let fileStore: ReceivedFileStore
    private let diagnostics: QuickShareDiagnostics

    private var advertiser: QuickShareAdvertiser?
    private var scanner: QuickShareScanner?

    private var receiveEnabled = false
    private var scanningEnabled = false
    // Never synchronously query the advertiser queue from an incoming callback
    // or while holding this lock: both introduce lock/queue deadlocks.
    private var advertisedEndpointID: String?
    private var displayName: String
    private var destinationDirectoryProvider: @Sendable () throws -> URL

    private var activeSessions: [UUID: QuickShareSession] = [:]
    private var activeQRSession: QuickShareQRSession?
    private var pendingQRFileURLs: [URL] = []
    private var qrSessionTimer: DispatchSourceTimer?
    private var qrGenerationToSendSession: [UUID: UUID] = [:]

    private let onEvent: @Sendable (QuickShareEvent) -> Void

    public init(
        displayName: String = Host.current().localizedName ?? "Mac",
        configuration: QuickShareConfiguration = .default,
        fileStore: ReceivedFileStore = ReceivedFileStore(),
        diagnostics: QuickShareDiagnostics = QuickShareDiagnostics(),
        destinationDirectoryProvider: @escaping @Sendable () throws -> URL = { try ReceivedFileStore.defaultDownloadsDirectory() },
        onEvent: @escaping @Sendable (QuickShareEvent) -> Void
    ) {
        self.displayName = displayName.isEmpty ? "Mac" : displayName
        self.configuration = configuration
        self.fileStore = fileStore
        self.diagnostics = diagnostics
        self.destinationDirectoryProvider = destinationDirectoryProvider
        self.onEvent = onEvent
    }

    public func cleanupStaleTemporaryFiles() -> Int {
        let count = fileStore.cleanupStaleTemporaryFiles()
        diagnostic("temporary_file_cleanup completed removed=\(count)")
        return count
    }

    private func diagnostic(_ message: @autoclosure () -> String) {
        diagnostics.log(message(), to: { [onEvent] in onEvent(.diagnosticLog($0)) })
    }

    /// Capture current discovery and handshake state when diagnostics is enabled mid-session.
    public func logDiagnosticSnapshot() {
        guard diagnostics.isEnabled else { return }
        lock.lock()
        let receiving = receiveEnabled
        let scanning = scanningEnabled
        let adv = advertiser
        let scn = scanner
        let sessions = Array(activeSessions.values)
        let qrActive = activeQRSession != nil
        lock.unlock()

        diagnostic("core snapshot receiveEnabled=\(receiving) scanningEnabled=\(scanning) qrActive=\(qrActive) activeSessions=\(sessions.count) transport=wifiLan")
        diagnostic("timeouts connect=\(configuration.connectionTimeout)s handshake=\(configuration.handshakeTimeout)s keepAlive=\(configuration.keepAliveInterval)s liveness=\(configuration.livenessTimeout)s")
        diagnostic("network interfaces: \(QuickShareDiscoverySupport.networkDiagnosticDescription(diagnostics: diagnostics))")
        adv?.logDiagnosticSnapshot()
        scn?.logDiagnosticSnapshot()
        for session in sessions { session.logDiagnosticSnapshot() }
    }

    // MARK: - Receive / Advertising

    public func setReceiveEnabled(_ enabled: Bool, displayName: String? = nil) {
        diagnostic("receive_setting enabled=\(enabled)")
        lock.lock()
        if let displayName, !displayName.isEmpty {
            self.displayName = displayName
        }
        guard enabled || receiveEnabled else {
            lock.unlock()
            return
        }
        receiveEnabled = enabled
        let currentName = self.displayName
        lock.unlock()

        if enabled {
            let adv = ensureAdvertiserLocked(initialName: currentName)
            adv.start(displayName: currentName)
        } else {
            lock.lock()
            let adv = advertiser
            let s = scanner
            lock.unlock()
            adv?.stop()
            s?.setExcludedEndpointID(nil)
        }
    }

    public func updateDisplayName(_ newName: String) {
        diagnostic("receiver_name changed")
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? (Host.current().localizedName ?? "Mac") : trimmed
        lock.lock()
        displayName = effective
        let adv = advertiser
        lock.unlock()
        adv?.updateDisplayName(effective)
    }

    public func updateDestinationDirectoryProvider(_ provider: @escaping @Sendable () throws -> URL) {
        diagnostic("destination_provider changed")
        lock.lock()
        destinationDirectoryProvider = provider
        lock.unlock()
    }

    // MARK: - Scanning / Discovery

    public func setScanningEnabled(_ enabled: Bool) {
        diagnostic("discovery_setting enabled=\(enabled)")
        lock.lock()
        guard enabled != scanningEnabled else {
            lock.unlock()
            return
        }
        scanningEnabled = enabled
        let advEndpoint = advertisedEndpointID
        lock.unlock()

        if enabled {
            let scn = ensureScanner()
            scn.setExcludedEndpointID(advEndpoint)
            scn.start()
        } else {
            lock.lock()
            let scn = scanner
            lock.unlock()
            scn?.stop()
        }
    }

    // MARK: - Consent & Session Controls

    /// Refresh send targets without withdrawing or replacing the Mac receiver.
    public func refreshReceivers() {
        diagnostic("discovery refresh_requested")
        lock.lock()
        let scanning = scanningEnabled
        let scn = scanner
        lock.unlock()

        if scanning {
            scn?.stop()
            scn?.start()
        }
    }

    /// Retry enabled discovery without changing preferences or canceling transfers.
    public func restartDiscovery() {
        diagnostic("discovery restart_requested")
        lock.lock()
        let receiving = receiveEnabled
        let scanning = scanningEnabled
        let name = displayName
        let adv = advertiser
        let scn = scanner
        lock.unlock()

        if receiving {
            adv?.stop()
            adv?.start(displayName: name)
        }
        if scanning {
            scn?.stop()
            scn?.start()
        }
    }

    public func submitInboundConsent(sessionID: UUID, token: UUID, accepted: Bool) {
        diagnostic("session=\(sessionID.uuidString) consent submitted accepted=\(accepted)")
        lock.lock()
        let session = activeSessions[sessionID]
        lock.unlock()
        session?.submitConsent(token: token, accepted: accepted)
    }

    public func cancelSession(sessionID: UUID) {
        diagnostic("session=\(sessionID.uuidString) cancellation requested")
        lock.lock()
        let session = activeSessions[sessionID]
        lock.unlock()
        session?.cancel()
    }

    // MARK: - Outbound Sends & QR Flow

    @discardableResult
    public func sendFiles(_ urls: [URL], toPeerID peerID: String) throws -> UUID {
        diagnostic("send requested files=\(urls.count) peer=\(diagnostics.identifier(peerID))")
        lock.lock()
        let scn = scanner
        let currentQR = activeQRSession
        lock.unlock()

        guard let entry = scn?.resolvedEntry(forPeerID: peerID) else {
            diagnostic("send rejected reason=receiver_unavailable")
            throw QuickShareCoreError.network("Selected device is no longer available on the network.")
        }
        let matchingQR = entry.peer.matchedByQRToken ? currentQR : nil
        return try startOutboundSession(urls: urls, peer: entry.peer, endpoint: entry.endpoint, qrSession: matchingQR)
    }

    @discardableResult
    public func startQRSession(for urls: [URL]) throws -> (generation: UUID, url: String) {
        diagnostic("qr creation_requested files=\(urls.count)")
        // Validate urls first before generating QR code (catches folders or missing files immediately)
        let (_, preflightHandles, _) = try OutgoingTransferHandler.prepareAttachments(urls: urls, configuration: configuration)
        for item in preflightHandles { try? item.handle.close() }

        let qrSession = try QuickShareQRSession()
        let generation = qrSession.generation
        let qrURL = qrSession.urlString

        lock.lock()
        qrSessionTimer?.cancel()
        activeQRSession = qrSession
        pendingQRFileURLs = urls

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + configuration.qrSessionTimeout)
        timer.setEventHandler { [weak self] in
            self?.expireQRSession(generation: generation)
        }
        qrSessionTimer = timer
        timer.resume()
        let scn = scanner
        let allowHidden = configuration.allowHiddenQRReceivers
        lock.unlock()

        setScanningEnabled(true)
        (scn ?? ensureScanner()).setQRSession(qrSession, allowHidden: allowHidden)

        onEvent(.qrStateChanged(.awaitingMatchingReceiver(generation: generation, url: qrURL)))
        diagnostic("qr created generation=\(generation.uuidString) lifetime=\(configuration.qrSessionTimeout)s")
        return (generation, qrURL)
    }

    public func cancelQRSession() {
        lock.lock()
        let oldGen = activeQRSession?.generation
        qrSessionTimer?.cancel()
        qrSessionTimer = nil
        activeQRSession = nil
        pendingQRFileURLs.removeAll()
        let scn = scanner
        lock.unlock()

        scn?.setQRSession(nil, allowHidden: configuration.allowHiddenQRReceivers)
        diagnostic("qr cancellation_requested active=\(oldGen != nil)")
        if let oldGen {
            onEvent(.qrStateChanged(.cancelled(generation: oldGen)))
        } else {
            onEvent(.qrStateChanged(.inactive))
        }
    }

    /// Graceful synchronous/bounded shutdown of discovery, QR state, and all active sessions.
    public func shutdown() {
        diagnostic("service shutdown_requested")
        lock.lock()
        receiveEnabled = false
        scanningEnabled = false
        qrSessionTimer?.cancel()
        qrSessionTimer = nil
        activeQRSession = nil
        pendingQRFileURLs.removeAll()
        let adv = advertiser
        let scn = scanner
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        lock.unlock()

        scn?.setQRSession(nil, allowHidden: false)
        scn?.stop()
        adv?.stop()
        for session in sessions {
            session.cancel()
        }
        diagnostic("service shutdown_dispatched sessionsCanceled=\(sessions.count)")
    }

    // MARK: - Internal Helpers

    private func ensureAdvertiserLocked(initialName: String) -> QuickShareAdvertiser {
        lock.lock()
        defer { lock.unlock() }
        if let existing = advertiser {
            return existing
        }
        let created = QuickShareAdvertiser(
            displayName: initialName,
            diagnostics: diagnostics,
            onStateChanged: { [weak self] state in
                guard let self else { return }
                self.lock.lock()
                switch state {
                case .advertising(let endpointID, _):
                    self.advertisedEndpointID = endpointID
                case .disabled, .failed, .starting, .stopping:
                    self.advertisedEndpointID = nil
                }
                let endpointID = self.advertisedEndpointID
                let scn = self.scanner
                self.lock.unlock()
                scn?.setExcludedEndpointID(endpointID)
                self.onEvent(.advertiserStateChanged(state))
            },
            onIncomingConnection: { [weak self] connection in
                self?.acceptInboundConnection(connection)
            },
            onDiagnostic: { [weak self] message in
                self?.onEvent(.diagnosticLog(message))
            }
        )
        advertiser = created
        return created
    }

    private func ensureScanner() -> QuickShareScanner {
        lock.lock()
        defer { lock.unlock() }
        if let existing = scanner {
            return existing
        }
        let created = QuickShareScanner(
            diagnostics: diagnostics,
            onPeersChanged: { [weak self] peers in
                self?.onEvent(.discoveredPeersChanged(peers))
            },
            onStateChanged: { [weak self] isBrowsing, error in
                self?.onEvent(.scannerStateChanged(isBrowsing: isBrowsing, error: error))
            },
            onQRMatch: { [weak self] peer, generation in
                self?.handleQRMatch(peer: peer, generation: generation)
            },
            onDiagnostic: { [weak self] message in
                self?.onEvent(.diagnosticLog(message))
            }
        )
        scanner = created
        return created
    }

    private func acceptInboundConnection(_ connection: NWConnection) {
        lock.lock()
        let allowed = receiveEnabled
        let resolvedName = displayName
        let advEndpoint = advertisedEndpointID ?? EndpointInfoCodec.generateEndpointID()
        let destProvider = destinationDirectoryProvider
        lock.unlock()

        guard allowed else {
            diagnostic("inbound rejected reason=receiving_disabled")
            connection.cancel()
            return
        }

        let sessionID = UUID()
        let sessionQueue = DispatchQueue(label: "com.androidfilesync.quickshare.inbound.\(sessionID.uuidString.prefix(8))", qos: .utility)
        let transport = LengthPrefixedConnection(
            connection: connection,
            queue: sessionQueue,
            maxFrameLength: configuration.maxFrameLength,
            diagnostics: diagnostics,
            onDiagnostic: { [weak self] message in
                self?.onEvent(.diagnosticLog("session=\(sessionID.uuidString) role=inbound: \(message)"))
            }
        )

        let session = QuickShareSession(
            id: sessionID,
            role: .inbound,
            queue: sessionQueue,
            configuration: configuration,
            diagnostics: diagnostics,
            transport: transport,
            localEndpointID: advEndpoint,
            localDisplayName: resolvedName,
            fileStore: fileStore,
            destinationDirectoryProvider: destProvider,
            onEvent: { [weak self] event in
                self?.handleSessionEvent(event, sessionID: sessionID)
            },
            onTerminated: { [weak self] terminatedID in
                self?.removeSession(id: terminatedID)
            }
        )

        lock.lock()
        activeSessions[sessionID] = session
        lock.unlock()
        session.start()
    }

    private func handleQRMatch(peer: QuickSharePeer, generation: UUID) {
        lock.lock()
        guard let currentQR = activeQRSession,
              currentQR.generation == generation,
              !pendingQRFileURLs.isEmpty else {
            lock.unlock()
            return
        }
        let urls = pendingQRFileURLs
        // Clear pending URLs synchronously so duplicate mDNS updates cannot trigger duplicate sends
        pendingQRFileURLs.removeAll()
        qrSessionTimer?.cancel()
        qrSessionTimer = nil
        lock.unlock()

        onEvent(.qrStateChanged(.matched(generation: generation, peerName: peer.displayName)))
        diagnostic("qr matched generation=\(generation.uuidString) peer=\(diagnostics.identifier(peer.id))")

        do {
            let sessionID = try sendFilesWithExplicitQR(urls, toPeer: peer, qrSession: currentQR)
            lock.lock()
            qrGenerationToSendSession[sessionID] = generation
            lock.unlock()
        } catch {
            diagnostic("qr send_failed error=\(QuickShareDiagnostics.errorSummary(error))")
            lock.lock()
            if activeQRSession?.generation == generation {
                activeQRSession = nil
            }
            let scn = scanner
            lock.unlock()
            scn?.setQRSession(nil, allowHidden: configuration.allowHiddenQRReceivers)
            onEvent(.qrStateChanged(.failed(generation: generation, reason: error.localizedDescription)))
        }
    }

    private func sendFilesWithExplicitQR(_ urls: [URL], toPeer peer: QuickSharePeer, qrSession: QuickShareQRSession) throws -> UUID {
        lock.lock()
        let scn = scanner
        lock.unlock()

        guard let entry = scn?.resolvedEntry(forPeerID: peer.id) else {
            throw QuickShareCoreError.network("Matched QR device disappeared before connection")
        }
        return try startOutboundSession(urls: urls, peer: peer, endpoint: entry.endpoint, qrSession: qrSession)
    }

    private func startOutboundSession(
        urls: [URL],
        peer: QuickSharePeer,
        endpoint: NWEndpoint,
        qrSession: QuickShareQRSession?
    ) throws -> UUID {
        let (attachments, prepared, totalBytes) = try OutgoingTransferHandler.prepareAttachments(
            urls: urls,
            configuration: configuration
        )

        lock.lock()
        let resolvedName = displayName
        let advEndpoint = advertisedEndpointID
        lock.unlock()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        let nwConnection = NWConnection(to: endpoint, using: params)

        let sessionQueue = DispatchQueue(
            label: "com.androidfilesync.quickshare.outbound.\(UUID().uuidString.prefix(8))",
            qos: .utility
        )
        let sessionID = UUID()
        let transport = LengthPrefixedConnection(
            connection: nwConnection,
            queue: sessionQueue,
            maxFrameLength: configuration.maxFrameLength,
            diagnostics: diagnostics,
            onDiagnostic: { [weak self] message in
                self?.onEvent(.diagnosticLog("session=\(sessionID.uuidString) role=outbound: \(message)"))
            }
        )

        diagnostic("session=\(sessionID.uuidString) outbound target=\(diagnostics.endpointSummary(endpoint)) deviceType=\(peer.deviceType) files=\(attachments.count) bytes=\(totalBytes) qrMatched=\(qrSession != nil)")
        let session = QuickShareSession(
            id: sessionID,
            role: .outbound,
            queue: sessionQueue,
            configuration: configuration,
            diagnostics: diagnostics,
            transport: transport,
            localEndpointID: advEndpoint ?? EndpointInfoCodec.generateEndpointID(),
            localDisplayName: resolvedName,
            peerName: peer.displayName,
            peerDeviceType: peer.deviceType,
            fileStore: fileStore,
            destinationDirectoryProvider: destinationDirectoryProvider,
            qrSession: qrSession,
            preparedAttachments: attachments,
            preparedFiles: prepared,
            totalBytes: totalBytes,
            onReceiverUnavailable: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let scanner = self.scanner
                self.lock.unlock()
                scanner?.receiverFailed(forPeerID: peer.id)
            },
            onEvent: { [weak self] event in
                self?.handleSessionEvent(event, sessionID: sessionID)
            },
            onTerminated: { [weak self] terminatedID in
                self?.removeSession(id: terminatedID)
            }
        )

        lock.lock()
        activeSessions[sessionID] = session
        lock.unlock()
        session.start()
        return sessionID
    }

    private func handleSessionEvent(_ event: QuickShareEvent, sessionID: UUID) {
        onEvent(event)

        if case .sessionUpdated(let snapshot) = event, snapshot.phase.isTerminal {
            lock.lock()
            let matchedQRGen = qrGenerationToSendSession.removeValue(forKey: sessionID)
            let isCurrentQR = matchedQRGen != nil && activeQRSession?.generation == matchedQRGen
            if isCurrentQR {
                activeQRSession = nil
            }
            let scn = scanner
            lock.unlock()

            if let gen = matchedQRGen, isCurrentQR {
                scn?.setQRSession(nil, allowHidden: configuration.allowHiddenQRReceivers)
                switch snapshot.phase {
                case .completed:
                    onEvent(.qrStateChanged(.finished(generation: gen)))
                case .cancelled:
                    onEvent(.qrStateChanged(.cancelled(generation: gen)))
                case .rejected, .failed:
                    onEvent(.qrStateChanged(.failed(generation: gen, reason: snapshot.errorMessage ?? "Transfer failed")))
                default:
                    break
                }
            }
        }
    }

    private func expireQRSession(generation: UUID) {
        lock.lock()
        guard activeQRSession?.generation == generation else {
            lock.unlock()
            return
        }
        activeQRSession = nil
        pendingQRFileURLs.removeAll()
        qrSessionTimer?.cancel()
        qrSessionTimer = nil
        let scn = scanner
        lock.unlock()

        diagnostic("qr expired generation=\(generation.uuidString)")
        scn?.setQRSession(nil, allowHidden: configuration.allowHiddenQRReceivers)
        onEvent(.qrStateChanged(.failed(generation: generation, reason: "QR code timed out before a matching phone appeared.")))
    }

    private func removeSession(id: UUID) {
        lock.lock()
        activeSessions.removeValue(forKey: id)
        lock.unlock()
    }
}
