import Foundation
import Network
import CryptoKit

protocol QuickShareFrameTransport: AnyObject {
    func start(
        onReady: @escaping () -> Void,
        onFrame: @escaping (Data) -> Void,
        onClosed: @escaping (Error?) -> Void
    )
    func sendFrame(_ payload: Data, completion: ((Error?) -> Void)?)
    func waitForQueuedWrites(_ completion: @escaping @Sendable (Error?) -> Void)
    func closeGracefully(finalFrame: Data?, drainTimeout: TimeInterval)
    func forceClose(error: Error?)
}

extension LengthPrefixedConnection: QuickShareFrameTransport {}

/// Role-specific Quick Share session running strictly on its own serial `DispatchQueue`.
final class QuickShareSession: @unchecked Sendable {
    enum InternalState: Equatable {
        case connecting
        // Inbound
        case awaitingConnectionRequest
        case awaitingClientInit
        case awaitingClientFinished
        case awaitingInboundConnectionResponse
        case inboundPairedKeyExchange
        case awaitingIntroduction
        case awaitingUserConsent
        case receivingFiles
        case finalizingInbound
        // Outbound
        case awaitingServerInit
        case awaitingOutboundConnectionResponse
        case outboundPairedKeyExchange
        case awaitingPeerConsent
        case sendingFiles
        case finishingOutbound
        // Terminal
        case terminal(QuickShareTransferPhase)
    }

    let id: UUID
    let role: QuickShareSessionRole
    private let queue: DispatchQueue
    private let configuration: QuickShareConfiguration
    private let diagnostics: QuickShareDiagnostics
    private let transport: QuickShareFrameTransport
    private let destinationDirectoryProvider: @Sendable () throws -> URL
    private let fileStore: ReceivedFileStore

    // Identity & peer context
    private let localEndpointID: String
    private let localDisplayName: String
    private var peerName: String
    private var peerDeviceType: QuickShareDeviceType

    // Cryptography & protocol helpers
    private let ukey2: UKEY2Engine
    private var secureChannel: SecureMessageChannel?
    private var isEncrypted = false
    private let bytesReassembler: PayloadBytesReassembler
    private var authKey: SymmetricKey?
    private var pinCode: String?

    // QR signing (outbound only)
    private let qrSession: QuickShareQRSession?

    // Paired key tracking (supports overlapping arrival order)
    private var receivedPairedKeyEncryption = false
    private var receivedPairedKeyResult = false

    // Transfer handlers & state
    private let incomingHandler: IncomingTransferHandler
    private let outgoingHandler: OutgoingTransferHandler
    private var attachments: [QuickShareAttachment]
    private var totalBytes: Int64
    private var bytesTransferred: Int64 = 0
    private var activeConsentToken: UUID?
    private var inFlightFileIO = 0
    private var peerClosedCleanlyWhileFinalizing = false
    private var outboundAllBytesProcessed = false
    private var localCancelRequested = false
    private var isFailing = false

    // Timers (all scheduled on `queue`)
    private var handshakeTimer: DispatchSourceTimer?
    private var receiverTimer: DispatchSourceTimer?
    private var reportedUnavailable = false
    private var consentTimer: DispatchSourceTimer?
    private var keepAliveTimer: DispatchSourceTimer?
    private var livenessTimer: DispatchSourceTimer?
    private var finishDrainTimer: DispatchSourceTimer?
    private var keepAliveSeqNum: UInt32 = 0

    // Timestamps & state tracking
    private var state: InternalState = .connecting {
        didSet {
            if state != oldValue { diagnostic("state \(oldValue) -> \(state)") }
        }
    }
    private let startedAt = Date()
    private var finishedAt: Date?
    private var lastErrorMessage: String?
    private var lastProgressLogAt: TimeInterval = 0
    private var lastLoggedFileIndex: Int?
    private var savedURLs: [URL] = []

    // Event sink (called from `queue`, consumer dispatches asynchronously)
    private let onEvent: @Sendable (QuickShareEvent) -> Void
    private let onTerminated: @Sendable (UUID) -> Void
    private let onReceiverUnavailable: @Sendable () -> Void

    init(
        id: UUID = UUID(),
        role: QuickShareSessionRole,
        queue: DispatchQueue? = nil,
        configuration: QuickShareConfiguration = .default,
        diagnostics: QuickShareDiagnostics = QuickShareDiagnostics(),
        transport: QuickShareFrameTransport,
        localEndpointID: String,
        localDisplayName: String,
        peerName: String = "Android Device",
        peerDeviceType: QuickShareDeviceType = .phone,
        fileStore: ReceivedFileStore = ReceivedFileStore(),
        destinationDirectoryProvider: @escaping @Sendable () throws -> URL = { try ReceivedFileStore.defaultDownloadsDirectory() },
        qrSession: QuickShareQRSession? = nil,
        preparedAttachments: [QuickShareAttachment] = [],
        preparedFiles: [OutgoingTransferHandler.PreparedFile] = [],
        totalBytes: Int64 = 0,
        onReceiverUnavailable: @escaping @Sendable () -> Void = {},
        onEvent: @escaping @Sendable (QuickShareEvent) -> Void,
        onTerminated: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.role = role
        self.queue = queue ?? DispatchQueue(label: "com.androidfilesync.quickshare.session.\(id.uuidString.prefix(8))", qos: .utility)
        self.configuration = configuration
        self.diagnostics = diagnostics
        self.transport = transport
        self.localEndpointID = localEndpointID
        self.localDisplayName = localDisplayName
        self.peerName = peerName
        self.peerDeviceType = peerDeviceType
        self.ukey2 = UKEY2Engine(role: role == .inbound ? .server : .client)
        self.bytesReassembler = PayloadBytesReassembler(
            maxPayloadBytes: configuration.maxBytesPayloadLength,
            maxAggregateBytes: configuration.maxAggregateBytesPayloadLength
        )
        self.fileStore = fileStore
        self.destinationDirectoryProvider = destinationDirectoryProvider
        self.qrSession = qrSession
        self.incomingHandler = IncomingTransferHandler(fileStore: fileStore)
        self.outgoingHandler = OutgoingTransferHandler(chunkSize: configuration.sendChunkSize)
        self.attachments = preparedAttachments
        self.totalBytes = totalBytes
        self.onEvent = onEvent
        self.onTerminated = onTerminated
        self.onReceiverUnavailable = onReceiverUnavailable

        if role == .outbound {
            self.outgoingHandler.loadPreparedFiles(preparedFiles, totalBytes: totalBytes)
        }
    }

    var sessionQueue: DispatchQueue { queue }

    func logDiagnosticSnapshot() {
        queue.async { [self] in
            diagnostic("snapshot encrypted=\(isEncrypted) pairedKeyEncryptionReceived=\(receivedPairedKeyEncryption) pairedKeyResultReceived=\(receivedPairedKeyResult) files=\(attachments.count) bytes=\(bytesTransferred)/\(totalBytes)")
        }
    }

    private func diagnostic(_ message: @autoclosure () -> String) {
        diagnostics.log("session=\(id.uuidString) role=\(role.rawValue) elapsed=\(String(format: "%.3f", Date().timeIntervalSince(startedAt)))s state=\(state): \(message())",
                        to: { [onEvent] in onEvent(.diagnosticLog($0)) })
    }

    func start() {
        queue.async { [self] in
            guard state == .connecting else { return }
            diagnostic("starting files=\(attachments.count) bytes=\(totalBytes) qrSend=\(qrSession != nil)")
            if role == .outbound { startReceiverDeadline() }
            else { startHandshakeDeadline() }
            emitSnapshot()

            transport.start(
                onReady: { [weak self] in
                    self?.handleTransportReady()
                },
                onFrame: { [weak self] data in
                    self?.handleIncomingFrame(data)
                },
                onClosed: { [weak self] error in
                    self?.handleTransportClosed(error: error)
                }
            )
        }
    }

    func submitConsent(token: UUID, accepted: Bool) {
        queue.async { [self] in
            guard role == .inbound,
                  state == .awaitingUserConsent,
                  let activeToken = activeConsentToken,
                  activeToken == token else {
                diagnostic("consent ignored reason=stale_or_invalid_request")
                return
            }
            activeConsentToken = nil
            diagnostic("local consent accepted=\(accepted)")
            consentTimer?.cancel()
            consentTimer = nil
            onEvent(.consentDismissed(sessionID: id))

            if !accepted {
                sendQuickShareResponseAndClose(status: .reject, finalPhase: .rejected, reason: .userRejected)
                return
            }

            do {
                let destDir = try destinationDirectoryProvider()
                try incomingHandler.acceptAndOpen(
                    attachments: attachments,
                    totalBytes: totalBytes,
                    destinationDirectory: destDir,
                    sessionID: id,
                    marginBytes: configuration.storageSafetyMarginBytes
                )
                state = .receivingFiles
                try sendQuickShareFrame(try QuickShareMetadataCodec.makeConnectionResponse(status: .accept))
                emitSnapshot()

                if attachments.isEmpty {
                    completeInboundSuccessfully()
                }
            } catch let error as QuickShareCoreError {
                if case .insufficientStorage = error {
                    sendQuickShareResponseAndClose(status: .notEnoughSpace, error: error)
                } else {
                    sendQuickShareResponseAndClose(status: .reject, error: error)
                }
            } catch {
                sendQuickShareResponseAndClose(status: .reject, error: QuickShareCoreError.fileIO(error.localizedDescription))
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !isTerminal else { return }
            diagnostic("local cancellation_requested")
            localCancelRequested = true

            if let token = activeConsentToken {
                activeConsentToken = nil
                onEvent(.consentDismissed(sessionID: id))
                _ = token
            }

            let cancelError = QuickShareCoreError.canceled(.userCanceled)
            if isEncrypted, let cancelData = try? QuickShareMetadataCodec.makeCancel(),
               let wrapped = try? wrapQuickShareFrameData(cancelData),
               let encryptedCancel = try? secureChannel?.encrypt(wrapped) {
                transport.sendFrame(encryptedCancel, completion: nil)
            }
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 1.0)
            finishTerminal(phase: .cancelled, error: cancelError)
        }
    }

    // MARK: - Transport Callbacks (executed on `queue`)

    private func handleTransportReady() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }
        diagnostic("TCP ready")
        receiverTimer?.cancel()
        receiverTimer = nil
        startHandshakeDeadline()

        if role == .inbound {
            state = .awaitingConnectionRequest
            emitSnapshot()
        } else {
            do {
                let connReq = try NearbyConnectionsCodec.makeConnectionRequest(
                    endpointID: localEndpointID,
                    displayName: localDisplayName
                )
                transport.sendFrame(connReq, completion: nil)
                diagnostic("send CONNECTION_REQUEST mediums=[wifiLan]")
                let clientInit = try ukey2.makeClientInit()
                transport.sendFrame(clientInit, completion: nil)
                diagnostic("send UKEY2_CLIENT_INIT")
                state = .awaitingServerInit
                startReceiverDeadline()
                emitSnapshot()
            } catch {
                failSession(with: error)
            }
        }
    }

    private func handleIncomingFrame(_ rawData: Data) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }

        if !isEncrypted || state == .inboundPairedKeyExchange || state == .outboundPairedKeyExchange {
            diagnostic("receive frame bytes=\(rawData.count) encrypted=\(isEncrypted)")
        }

        do {
            if isEncrypted {
                resetLivenessWatchdog()
                // Strict enforcement: once encrypted, plaintext fallback is never accepted.
                guard let channel = secureChannel else {
                    throw QuickShareCoreError.cryptographicError("Missing SecureMessage channel")
                }
                let decryptedOfflineBytes = try channel.decrypt(rawData)
                try handleDecryptedOfflineFrame(decryptedOfflineBytes)
            } else {
                try handlePlaintextFrame(rawData)
            }
        } catch let alert as UKEY2AlertPayload {
            if let alertBytes = alert.serializedAlertMessage {
                transport.sendFrame(alertBytes, completion: nil)
            }
            failSession(with: QuickShareCoreError.ukey2Error(alert.message))
        } catch {
            failSession(with: error)
        }
    }

    private func handleTransportClosed(error: Error?) {
        dispatchPrecondition(condition: .onQueue(queue))
        // forceClose can invoke this callback synchronously while failSession
        // is already cleaning up the same failure.
        guard !isTerminal, !isFailing else { return }
        diagnostic("TCP closed error=\(QuickShareDiagnostics.errorSummary(error))")

        if let error {
            if role == .outbound, state == .connecting || state == .awaitingServerInit {
                reportReceiverUnavailable()
            }
            failSession(with: error)
            return
        }

        switch state {
        case .receivingFiles, .finalizingInbound:
            if inFlightFileIO > 0 {
                peerClosedCleanlyWhileFinalizing = true
                state = .finalizingInbound
                return
            }
            if incomingHandler.allFilesCompleted {
                completeInboundSuccessfully()
            } else {
                failSession(with: QuickShareCoreError.protocolError("Sender disconnected before all files finished"))
            }

        case .finishingOutbound:
            if outboundAllBytesProcessed {
                completeOutboundSuccessfully()
            } else {
                failSession(with: QuickShareCoreError.network("Connection closed while finishing send"))
            }

        default:
            failSession(with: QuickShareCoreError.network("Peer closed connection unexpectedly"))
        }
    }

    // MARK: - Plaintext Phase

    private func handlePlaintextFrame(_ frameData: Data) throws {
        dispatchPrecondition(condition: .onQueue(queue))

        switch (role, state) {
        case (.inbound, .awaitingConnectionRequest):
            let endpointInfo = try NearbyConnectionsCodec.decodeConnectionRequest(frameData)
            peerName = endpointInfo.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? endpointInfo.name!
                : "Android Device"
            peerDeviceType = endpointInfo.deviceType
            diagnostic("receive CONNECTION_REQUEST deviceType=\(endpointInfo.deviceType) version=\(endpointInfo.version)")
            state = .awaitingClientInit
            emitSnapshot()

        case (.inbound, .awaitingClientInit):
            let serverInit = try ukey2.processClientInitAndMakeServerInit(frameData)
            transport.sendFrame(serverInit, completion: nil)
            diagnostic("receive UKEY2_CLIENT_INIT; send UKEY2_SERVER_INIT")
            state = .awaitingClientFinished

        case (.inbound, .awaitingClientFinished):
            let result = try ukey2.processClientFinished(frameData)
            try installUKEY2Result(result)
            diagnostic("receive UKEY2_CLIENT_FINISH; keys established")
            state = .awaitingInboundConnectionResponse
            emitSnapshot()

        case (.inbound, .awaitingInboundConnectionResponse):
            let accepted = try NearbyConnectionsCodec.decodeConnectionResponse(frameData)
            diagnostic("receive CONNECTION_RESPONSE accepted=\(accepted)")
            guard accepted else {
                finishTerminal(phase: .rejected, error: QuickShareCoreError.canceled(.userRejected))
                transport.closeGracefully(finalFrame: nil, drainTimeout: 0.5)
                return
            }
            let myResp = try NearbyConnectionsCodec.makeConnectionResponse(accepted: true)
            transport.sendFrame(myResp, completion: nil)
            diagnostic("send CONNECTION_RESPONSE accepted=true; enabling encryption")

            // Transition permanently to encrypted SecureMessage phase
            isEncrypted = true
            startKeepAliveTimers()

            let pairedEnc = try QuickShareMetadataCodec.makePairedKeyEncryption()
            try sendQuickShareFrame(pairedEnc)
            state = .inboundPairedKeyExchange
            emitSnapshot()

        case (.outbound, .awaitingServerInit):
            let (clientFinish, result) = try ukey2.processServerInit(frameData)
            receiverTimer?.cancel()
            receiverTimer = nil
            try installUKEY2Result(result)
            diagnostic("receive UKEY2_SERVER_INIT; keys established; send UKEY2_CLIENT_FINISH")
            transport.sendFrame(clientFinish, completion: nil)

            let myResp = try NearbyConnectionsCodec.makeConnectionResponse(accepted: true)
            transport.sendFrame(myResp, completion: nil)
            diagnostic("send CONNECTION_RESPONSE accepted=true")

            state = .awaitingOutboundConnectionResponse
            emitSnapshot()

        case (.outbound, .awaitingOutboundConnectionResponse):
            let accepted = try NearbyConnectionsCodec.decodeConnectionResponse(frameData)
            diagnostic("receive CONNECTION_RESPONSE accepted=\(accepted)")
            guard accepted else {
                finishTerminal(phase: .rejected, error: QuickShareCoreError.canceled(.userRejected))
                transport.closeGracefully(finalFrame: nil, drainTimeout: 0.5)
                return
            }

            // Transition permanently to encrypted SecureMessage phase
            isEncrypted = true
            startKeepAliveTimers()

            let qrSig = try qrSession.map { session -> Data in
                guard let key = authKey else {
                    throw QuickShareCoreError.ukey2Error("Missing authKey for QR signature")
                }
                return try session.signAuthKey(key)
            }
            let pairedEnc = try QuickShareMetadataCodec.makePairedKeyEncryption(qrCodeHandshakeData: qrSig)
            try sendQuickShareFrame(pairedEnc)
            state = .outboundPairedKeyExchange
            emitSnapshot()

        default:
            throw QuickShareCoreError.protocolError("Unexpected plaintext frame in state \(state)")
        }
    }

    private func installUKEY2Result(_ result: UKEY2Result) throws {
        secureChannel = try result.makeSecureChannel()
        authKey = result.authKey
        pinCode = result.pinCode
    }

    // MARK: - Encrypted OfflineFrame & Payload Dispatch

    private func handleDecryptedOfflineFrame(_ offlineBytes: Data) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        let decoded = try NearbyConnectionsCodec.decodeDecryptedOfflineFrame(offlineBytes)

        switch decoded {
        case .keepAlive(let ack, let seq):
            // Never acknowledge a KeepAlive ACK — prevents infinite ping-pong loops.
            if !ack {
                let reply = try NearbyConnectionsCodec.makeKeepAlive(ack: true, sequenceNumber: seq)
                try sendEncryptedOfflineFrame(reply)
            }

        case .disconnection(let requestSafe, let ackSafe):
            diagnostic("receive DISCONNECTION requestSafe=\(requestSafe) ackSafe=\(ackSafe) encrypted=\(isEncrypted) pairedKeyEncryptionReceived=\(receivedPairedKeyEncryption) pairedKeyResultReceived=\(receivedPairedKeyResult)")
            if state == .finalizingInbound || state == .receivingFiles {
                if inFlightFileIO > 0 {
                    peerClosedCleanlyWhileFinalizing = true
                    state = .finalizingInbound
                } else if incomingHandler.allFilesCompleted {
                    completeInboundSuccessfully()
                } else {
                    failSession(with: QuickShareCoreError.canceled(.remoteCanceled))
                }
            } else if state == .finishingOutbound && outboundAllBytesProcessed {
                completeOutboundSuccessfully()
            } else if state == .awaitingPeerConsent || state == .sendingFiles {
                failSession(with: QuickShareCoreError.canceled(.remoteCanceled))
            } else if role == .outbound, state == .outboundPairedKeyExchange {
                failSession(with: QuickShareCoreError.protocolError(
                    "Peer disconnected during transfer setup. The phone ended verification before any files were sent. Keep it unlocked, open Quick Share Receive, select Everyone for 10 minutes, then try again."
                ))
            } else {
                failSession(with: QuickShareCoreError.protocolError("Peer disconnected during transfer setup"))
            }

        case .bandwidthUpgradeNegotiation(let medium):
            let desc = medium.map { "\($0)" } ?? "unknown"
            diagnostic("receive BANDWIDTH_UPGRADE_NEGOTIATION medium=\(desc)")
            throw QuickShareCoreError.unsupportedMedium("Unsupported bandwidth upgrade requested (\(desc))")

        case .payloadTransfer(let transfer):
            guard transfer.hasPayloadHeader, transfer.payloadHeader.hasType else {
                throw QuickShareCoreError.requiredFieldMissing("payloadHeader.type")
            }
            switch transfer.payloadHeader.type {
            case .bytes:
                if let assembled = try bytesReassembler.ingest(transfer) {
                    let inner = try QuickShareMetadataCodec.decode(assembled.data, configuration: configuration)
                    try handleQuickShareFrame(inner)
                }
            case .file:
                guard role == .inbound, state == .receivingFiles else {
                    throw QuickShareCoreError.protocolError("Received unexpected FILE chunk in state \(state)")
                }
                handleIncomingFileChunk(transfer)
            default:
                throw QuickShareCoreError.unsupportedAttachment("Unsupported payload type \(transfer.payloadHeader.type)")
            }

        case .other(let frameType):
            diagnostic("ignored encrypted OfflineFrame type=\(frameType)")
        }
    }

    private func handleQuickShareFrame(_ frame: DecodedQuickShareFrame) throws {
        dispatchPrecondition(condition: .onQueue(queue))

        switch frame {
        case .progressUpdate: break
        default: diagnostic("receive \(frame.diagnosticSummary)")
        }

        if case .cancel = frame {
            let reason: QuickShareCoreError = .canceled(.remoteCanceled)
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 0.5)
            if state == .awaitingUserConsent, activeConsentToken != nil {
                activeConsentToken = nil
                onEvent(.consentDismissed(sessionID: id))
            }
            finishTerminal(phase: .cancelled, error: reason)
            return
        }

        switch (role, state, frame) {
        case (.inbound, .inboundPairedKeyExchange, .pairedKeyEncryption):
            guard !receivedPairedKeyEncryption else {
                throw QuickShareCoreError.protocolError("Duplicate PairedKeyEncryption frame")
            }
            receivedPairedKeyEncryption = true
            try sendQuickShareFrame(try QuickShareMetadataCodec.makePairedKeyResult(status: .unable))
            if receivedPairedKeyResult {
                state = .awaitingIntroduction
            }

        case (.inbound, .inboundPairedKeyExchange, .pairedKeyResult(let status)):
            guard !receivedPairedKeyResult else {
                throw QuickShareCoreError.protocolError("Duplicate PairedKeyResult frame")
            }
            try validatePeerVerificationResult(status)
            receivedPairedKeyResult = true
            if receivedPairedKeyEncryption {
                state = .awaitingIntroduction
            }

        case (.inbound, .awaitingIntroduction, .introduction(let parsedAttachments, let parsedTotal)):
            try handleInboundIntroduction(parsedAttachments, totalBytes: parsedTotal)

        case (.inbound, .awaitingUserConsent, .response(status: .accept)),
             (.inbound, .receivingFiles, .response(status: .accept)),
             (.inbound, .finalizingInbound, .response(status: .accept)):
            // Android can confirm its own side after INTRODUCTION. This is not
            // the receiver's consent: retain the local token, deadline and state.
            // Also tolerate an in-flight confirmation after local acceptance.
            diagnostic("sender confirmed setup; preserving receiver consent")

        case (.inbound, .awaitingUserConsent, .progressUpdate),
             (.inbound, .receivingFiles, .progressUpdate),
             (.inbound, .finalizingInbound, .progressUpdate):
            // Advisory sender telemetry is not a consent or completion signal.
            // Keep local consent and use validated FILE bytes/EOF for progress.
            break

        case (.outbound, .outboundPairedKeyExchange, .pairedKeyEncryption):
            guard !receivedPairedKeyEncryption else {
                throw QuickShareCoreError.protocolError("Duplicate PairedKeyEncryption frame")
            }
            receivedPairedKeyEncryption = true
            try sendQuickShareFrame(try QuickShareMetadataCodec.makePairedKeyResult(status: .unable))
            if receivedPairedKeyResult {
                try beginOutboundIntroduction()
            }

        case (.outbound, .outboundPairedKeyExchange, .pairedKeyResult(let status)):
            guard !receivedPairedKeyResult else {
                throw QuickShareCoreError.protocolError("Duplicate PairedKeyResult frame")
            }
            try validatePeerVerificationResult(status)
            receivedPairedKeyResult = true
            if receivedPairedKeyEncryption {
                try beginOutboundIntroduction()
            }

        case (.outbound, .awaitingPeerConsent, .response(let status)):
            try handleOutboundPeerResponse(status)

        default:
            throw QuickShareCoreError.protocolError("Unexpected Quick Share frame \(frame.diagnosticSummary) in state \(state)")
        }
    }

    private func validatePeerVerificationResult(_ status: Sharing_Nearby_PairedKeyResultFrame.Status) throws {
        switch status {
        case .success, .unable:
            // An unverified contact can still transfer with explicit consent.
            // This never overrides a failed verification or local approval.
            return
        case .fail, .unknown:
            throw QuickShareCoreError.protocolError("Paired key verification was rejected by the other device.")
        }
    }

    // MARK: - Inbound Introduction & File Streaming

    private func handleInboundIntroduction(_ parsedAttachments: [QuickShareAttachment], totalBytes parsedTotal: Int64) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        cancelHandshakeDeadline()

        do {
            let destDir = try destinationDirectoryProvider()
            try ReceivedFileStore.checkAvailableSpace(
                forTotalBytes: parsedTotal,
                marginBytes: configuration.storageSafetyMarginBytes,
                at: destDir
            )
        } catch let error as QuickShareCoreError {
            if case .insufficientStorage = error {
                sendQuickShareResponseAndClose(status: .notEnoughSpace, error: error)
            } else {
                sendQuickShareResponseAndClose(status: .reject, error: error)
            }
            return
        }

        self.attachments = parsedAttachments
        self.totalBytes = parsedTotal
        let consentToken = UUID()
        self.activeConsentToken = consentToken
        self.state = .awaitingUserConsent

        startLocalConsentDeadline(for: consentToken)
        emitSnapshot()

        let request = QuickShareConsentRequest(
            sessionID: id,
            consentToken: consentToken,
            peerName: peerName,
            peerDeviceType: peerDeviceType,
            pinCode: pinCode ?? "----",
            attachments: parsedAttachments,
            totalBytes: parsedTotal
        )
        onEvent(.inboundConsentRequired(request))
    }

    private func handleIncomingFileChunk(_ transfer: Location_Nearby_Connections_PayloadTransferFrame) {
        dispatchPrecondition(condition: .onQueue(queue))
        inFlightFileIO += 1

        incomingHandler.processFileChunk(transfer, completionQueue: queue) { [weak self] result in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.inFlightFileIO = max(0, self.inFlightFileIO - 1)

            guard !self.isTerminal else { return }

            switch result {
            case .failure(let error):
                if let coreErr = error as? QuickShareCoreError,
                   case .canceled(.remoteCanceled) = coreErr {
                    self.finishTerminal(phase: .cancelled, error: coreErr)
                } else {
                    self.failSession(with: error)
                }

            case .success(let (written, allCompleted)):
                self.bytesTransferred = written
                if allCompleted {
                    self.completeInboundSuccessfully()
                } else if self.peerClosedCleanlyWhileFinalizing && self.inFlightFileIO == 0 {
                    self.failSession(with: QuickShareCoreError.protocolError("Transfer ended before all files finalized"))
                } else {
                    self.emitSnapshot()
                }
            }
        }
    }

    private func completeInboundSuccessfully() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }
        state = .finalizingInbound
        bytesTransferred = totalBytes
        savedURLs = incomingHandler.completedFileURLs
        let disconnectData = try? makeOutboundDisconnectionPacket()
        transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 1.5)
        finishTerminal(phase: .completed, error: nil)
    }

    // MARK: - Outbound Introduction & Streaming

    private func beginOutboundIntroduction() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        cancelHandshakeDeadline()
        let introData = try QuickShareMetadataCodec.makeIntroduction(attachments: attachments)
        try sendQuickShareFrame(introData)
        state = .awaitingPeerConsent
        startPeerConsentDeadline()
        emitSnapshot()
    }

    private func handleOutboundPeerResponse(_ status: Sharing_Nearby_ConnectionResponseFrame.Status) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        consentTimer?.cancel()
        consentTimer = nil

        switch status {
        case .accept:
            state = .sendingFiles
            emitSnapshot()
            pumpNextOutboundChunk()

        case .reject, .unknown:
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 0.5)
            finishTerminal(phase: .rejected, error: QuickShareCoreError.canceled(.userRejected))

        case .notEnoughSpace:
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 0.5)
            finishTerminal(phase: .failed, error: QuickShareCoreError.canceled(.notEnoughSpace))

        case .timedOut:
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 0.5)
            finishTerminal(phase: .failed, error: QuickShareCoreError.canceled(.timedOut))

        case .unsupportedAttachmentType:
            let disconnectData = try? makeOutboundDisconnectionPacket()
            transport.closeGracefully(finalFrame: disconnectData, drainTimeout: 0.5)
            finishTerminal(phase: .failed, error: QuickShareCoreError.canceled(.unsupportedAttachmentType))
        }
    }

    private func pumpNextOutboundChunk() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state == .sendingFiles, !isTerminal else { return }

        outgoingHandler.readNextStep(completionQueue: queue) { [weak self] result in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            guard self.state == .sendingFiles, !self.isTerminal else { return }

            switch result {
            case .failure(let error):
                self.failSession(with: error)

            case .success(.finishedAll):
                self.beginOutboundFinishing()

            case .success(.chunk(let payloadID, let totalSize, let offset, let data, let sendTrailingEOF)):
                do {
                    if totalSize == 0 {
                        // Zero-byte file: emit a single LAST_CHUNK packet at offset 0.
                        let eofFrame = try PayloadTransferCodec.makeFileDataFrame(
                            payloadID: payloadID,
                            totalSize: 0,
                            offset: 0,
                            chunkData: Data(),
                            isLastChunk: true
                        )
                        try self.sendEncryptedOfflineFrame(eofFrame) { [weak self] sendError in
                            guard let self else { return }
                            if let sendError {
                                self.failSession(with: sendError)
                                return
                            }
                            self.pumpNextOutboundChunk()
                        }
                    } else {
                        let dataFrame = try PayloadTransferCodec.makeFileDataFrame(
                            payloadID: payloadID,
                            totalSize: totalSize,
                            offset: offset,
                            chunkData: data,
                            isLastChunk: false
                        )
                        let sentChunkSize = Int64(data.count)
                        if sendTrailingEOF {
                            try self.sendEncryptedOfflineFrame(dataFrame) { [weak self] sendError in
                                guard let self else { return }
                                if let sendError {
                                    self.failSession(with: sendError)
                                    return
                                }
                                self.bytesTransferred += sentChunkSize
                                self.emitSnapshot()
                            }
                            let eofFrame = try PayloadTransferCodec.makeFileDataFrame(
                                payloadID: payloadID,
                                totalSize: totalSize,
                                offset: offset + sentChunkSize,
                                chunkData: Data(),
                                isLastChunk: true
                            )
                            try self.sendEncryptedOfflineFrame(eofFrame) { [weak self] eofErr in
                                guard let self else { return }
                                if let eofErr {
                                    self.failSession(with: eofErr)
                                    return
                                }
                                self.pumpNextOutboundChunk()
                            }
                        } else {
                            try self.sendEncryptedOfflineFrame(dataFrame) { [weak self] sendError in
                                guard let self else { return }
                                if let sendError {
                                    self.failSession(with: sendError)
                                    return
                                }
                                self.bytesTransferred += sentChunkSize
                                self.emitSnapshot()
                                self.pumpNextOutboundChunk()
                            }
                        }
                    }
                } catch {
                    self.failSession(with: error)
                }
            }
        }
    }

    private func beginOutboundFinishing() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }
        state = .finishingOutbound
        emitSnapshot()

        // Wait for all file data & LAST_CHUNK EOF frames to complete socket write before terminating.
        transport.waitForQueuedWrites { [weak self] err in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            guard !self.isTerminal else { return }

            if let err {
                self.failSession(with: err)
                return
            }

            self.outboundAllBytesProcessed = true
            let disconnectPacket = try? self.makeOutboundDisconnectionPacket()
            if let disconnectPacket {
                self.transport.sendFrame(disconnectPacket) { [weak self] discErr in
                    guard let self else { return }
                    dispatchPrecondition(condition: .onQueue(self.queue))
                    guard !self.isTerminal else { return }
                    if let discErr {
                        self.failSession(with: discErr)
                        return
                    }
                    // Give peer a brief moment to send its Disconnection / close TCP; otherwise close cleanly.
                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.schedule(deadline: .now() + 1.5)
                    timer.setEventHandler { [weak self] in
                        self?.completeOutboundSuccessfully()
                    }
                    self.finishDrainTimer = timer
                    timer.resume()
                }
            } else {
                self.completeOutboundSuccessfully()
            }
        }
    }

    private func completeOutboundSuccessfully() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }
        transport.closeGracefully(finalFrame: nil, drainTimeout: 0.5)
        bytesTransferred = totalBytes
        finishTerminal(phase: .completed, error: nil)
    }

    // MARK: - Outbound Frame Helpers

    private func sendQuickShareFrame(_ serializedQuickShare: Data, completion: ((Error?) -> Void)? = nil) throws {
        if let decoded = try? QuickShareMetadataCodec.decode(serializedQuickShare, configuration: configuration) {
            diagnostic("send \(decoded.diagnosticSummary)")
        }
        let frames = try PayloadTransferCodec.makeBytesPayloadFrames(
            data: serializedQuickShare,
            payloadID: Int64.random(in: 1...Int64.max)
        )
        for (index, offlineFrameData) in frames.enumerated() {
            let isLast = index == frames.count - 1
            try sendEncryptedOfflineFrame(offlineFrameData, completion: isLast ? completion : nil)
        }
    }

    private func wrapQuickShareFrameData(_ serializedQuickShare: Data) throws -> Data {
        let frames = try PayloadTransferCodec.makeBytesPayloadFrames(
            data: serializedQuickShare,
            payloadID: Int64.random(in: 1...Int64.max)
        )
        return frames[0]
    }

    private func sendEncryptedOfflineFrame(_ offlineFrameData: Data, completion: ((Error?) -> Void)? = nil) throws {
        guard isEncrypted, let channel = secureChannel else {
            throw QuickShareCoreError.cryptographicError("Attempted encrypted send before channel established")
        }
        let encrypted = try channel.encrypt(offlineFrameData)
        transport.sendFrame(encrypted, completion: completion)
    }

    private func makeOutboundDisconnectionPacket() throws -> Data {
        let offline = try NearbyConnectionsCodec.makeDisconnection()
        if isEncrypted, let channel = secureChannel {
            return try channel.encrypt(offline)
        }
        return offline
    }

    private func sendQuickShareResponseAndClose(
        status: Sharing_Nearby_ConnectionResponseFrame.Status,
        finalPhase: QuickShareTransferPhase? = nil,
        reason: QuickShareCancellationReason? = nil,
        error: QuickShareCoreError? = nil
    ) {
        if let resp = try? QuickShareMetadataCodec.makeConnectionResponse(status: status) {
            try? sendQuickShareFrame(resp)
        }
        let disconnectPacket = try? makeOutboundDisconnectionPacket()
        transport.closeGracefully(finalFrame: disconnectPacket, drainTimeout: 1.0)
        if let finalPhase {
            finishTerminal(phase: finalPhase, error: reason.map { QuickShareCoreError.canceled($0) } ?? error)
        } else {
            failSession(with: error ?? QuickShareCoreError.protocolError("Transfer rejected"))
        }
    }

    // MARK: - Deadlines & Keep-Alive

    private func reportReceiverUnavailable() {
        guard role == .outbound, !reportedUnavailable else { return }
        reportedUnavailable = true
        onReceiverUnavailable()
    }

    private func startReceiverDeadline() {
        receiverTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.connectionTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal,
                  self.state == .connecting || self.state == .awaitingServerInit else { return }
            self.diagnostic("deadline_expired kind=receiver")
            self.reportReceiverUnavailable()
            self.failSession(with: QuickShareCoreError.timedOut(
                "The receiver is unavailable or not responding. Open Quick Share's receive view on the phone and try again."
            ))
        }
        receiverTimer = timer
        timer.resume()
    }

    private func startHandshakeDeadline() {
        handshakeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.handshakeTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal else { return }
            self.diagnostic("deadline_expired kind=handshake")
            self.failSession(with: QuickShareCoreError.timedOut("Quick Share handshake timed out"))
        }
        handshakeTimer = timer
        timer.resume()
    }

    private func cancelHandshakeDeadline() {
        handshakeTimer?.cancel()
        handshakeTimer = nil
    }

    private func startLocalConsentDeadline(for token: UUID) {
        consentTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.localConsentTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal,
                  self.state == .awaitingUserConsent,
                  self.activeConsentToken == token else { return }
            self.diagnostic("deadline_expired kind=local_consent")
            self.activeConsentToken = nil
            self.onEvent(.consentDismissed(sessionID: self.id))
            self.sendQuickShareResponseAndClose(
                status: .timedOut,
                finalPhase: .failed,
                error: QuickShareCoreError.canceled(.timedOut)
            )
        }
        consentTimer = timer
        timer.resume()
    }

    private func startPeerConsentDeadline() {
        consentTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.peerConsentTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal, self.state == .awaitingPeerConsent else { return }
            self.diagnostic("deadline_expired kind=peer_consent")
            self.failSession(with: QuickShareCoreError.canceled(.timedOut))
        }
        consentTimer = timer
        timer.resume()
    }

    private func startKeepAliveTimers() {
        keepAliveTimer?.cancel()
        let kaTimer = DispatchSource.makeTimerSource(queue: queue)
        kaTimer.schedule(
            deadline: .now() + configuration.keepAliveInterval,
            repeating: configuration.keepAliveInterval
        )
        kaTimer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal, self.isEncrypted else { return }
            self.keepAliveSeqNum &+= 1
            if let ka = try? NearbyConnectionsCodec.makeKeepAlive(ack: false, sequenceNumber: self.keepAliveSeqNum) {
                try? self.sendEncryptedOfflineFrame(ka)
            }
        }
        keepAliveTimer = kaTimer
        kaTimer.resume()
        resetLivenessWatchdog()
    }

    private func resetLivenessWatchdog() {
        guard isEncrypted, !isTerminal else { return }
        livenessTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.livenessTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isTerminal else { return }
            self.diagnostic("deadline_expired kind=liveness")
            self.failSession(with: QuickShareCoreError.timedOut("Lost connection with remote device"))
        }
        livenessTimer = timer
        timer.resume()
    }

    // MARK: - Termination & Snapshots

    private var isTerminal: Bool {
        if case .terminal = state { return true }
        return false
    }

    private func failSession(with error: Error) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal, !isFailing else { return }
        isFailing = true
        defer { isFailing = false }
        diagnostic("failure encrypted=\(isEncrypted) bytes=\(bytesTransferred)/\(totalBytes) error=\(QuickShareDiagnostics.errorSummary(error))")

        if role == .inbound, state == .awaitingIntroduction {
            if let coreErr = error as? QuickShareCoreError {
                switch coreErr {
                case .unsupportedAttachment:
                    sendQuickShareResponseAndClose(status: .unsupportedAttachmentType, finalPhase: .failed, error: coreErr)
                    return
                case .insufficientStorage:
                    sendQuickShareResponseAndClose(status: .notEnoughSpace, finalPhase: .failed, error: coreErr)
                    return
                default:
                    sendQuickShareResponseAndClose(status: .reject, finalPhase: .failed, error: coreErr)
                    return
                }
            }
        }

        if let token = activeConsentToken {
            activeConsentToken = nil
            onEvent(.consentDismissed(sessionID: id))
            _ = token
        }

        transport.forceClose(error: error)
        if let coreErr = error as? QuickShareCoreError, case .canceled(let reason) = coreErr {
            let phase: QuickShareTransferPhase = (reason == .userRejected) ? .rejected
                : (reason == .userCanceled || reason == .remoteCanceled) ? .cancelled : .failed
            finishTerminal(phase: phase, error: coreErr)
        } else {
            finishTerminal(phase: .failed, error: error)
        }
    }

    private func finishTerminal(phase: QuickShareTransferPhase, error: Error?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isTerminal else { return }
        diagnostic("finished phase=\(phase.rawValue) files=\(attachments.count) bytes=\(bytesTransferred)/\(totalBytes) savedFiles=\(savedURLs.count) error=\(QuickShareDiagnostics.errorSummary(error))")
        receiverTimer?.cancel()
        receiverTimer = nil

        handshakeTimer?.cancel()
        handshakeTimer = nil
        consentTimer?.cancel()
        consentTimer = nil
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        livenessTimer?.cancel()
        livenessTimer = nil
        finishDrainTimer?.cancel()
        finishDrainTimer = nil

        bytesReassembler.reset()

        if role == .inbound && phase != .completed {
            diagnostic("partial_file_cleanup requested")
            incomingHandler.abortAndCleanUp()
        }
        if role == .outbound {
            outgoingHandler.closeAllHandles()
            diagnostic("source_file_handles closed")
        }

        state = .terminal(phase)
        finishedAt = Date()
        lastErrorMessage = error?.localizedDescription
        emitSnapshot(forcedPhase: phase)
        onTerminated(id)
    }

    private func emitSnapshot(forcedPhase: QuickShareTransferPhase? = nil) {
        let uiPhase = forcedPhase ?? mapPhase(from: state)
        let currentIndex: Int
        let currentName: String?
        if role == .inbound {
            let info = incomingHandler.currentFileSummary
            currentIndex = info.index
            currentName = info.name
        } else {
            let info = outgoingHandler.currentProgressInfo
            currentIndex = info.fileIndex
            currentName = info.fileName
        }

        if diagnostics.isEnabled, uiPhase == .transferring {
            let now = ProcessInfo.processInfo.systemUptime
            if currentIndex != lastLoggedFileIndex || now - lastProgressLogAt >= 5 {
                diagnostic("transfer_progress fileIndex=\(currentIndex) files=\(attachments.count) bytes=\(bytesTransferred)/\(totalBytes)")
                lastProgressLogAt = now
                lastLoggedFileIndex = currentIndex
            }
        }

        let snapshot = QuickShareTransferSnapshot(
            sessionID: id,
            role: role,
            peerName: peerName,
            peerDeviceType: peerDeviceType,
            pinCode: pinCode,
            attachments: attachments,
            bytesTransferred: bytesTransferred,
            totalBytes: totalBytes,
            currentFileIndex: currentIndex,
            currentFileName: currentName,
            phase: uiPhase,
            savedURLs: savedURLs,
            errorMessage: lastErrorMessage,
            startedAt: startedAt,
            finishedAt: finishedAt
        )
        onEvent(.sessionUpdated(snapshot))
    }

    private func mapPhase(from internalState: InternalState) -> QuickShareTransferPhase {
        switch internalState {
        case .connecting:
            return .connecting
        case .awaitingConnectionRequest, .awaitingClientInit, .awaitingClientFinished,
             .awaitingInboundConnectionResponse, .inboundPairedKeyExchange, .awaitingIntroduction,
             .awaitingServerInit, .awaitingOutboundConnectionResponse, .outboundPairedKeyExchange:
            return .handshaking
        case .awaitingUserConsent, .awaitingPeerConsent:
            return .awaitingConsent
        case .receivingFiles, .sendingFiles:
            return .transferring
        case .finalizingInbound, .finishingOutbound:
            return .finalizing
        case .terminal(let phase):
            return phase
        }
    }
}
