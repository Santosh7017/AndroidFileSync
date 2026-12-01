import Foundation

/// Typed configuration bounds, timeouts, and capability gates for Quick Share sessions.
public struct QuickShareConfiguration: Sendable, Equatable {
    public var maxFrameLength: Int
    public var maxBytesPayloadLength: Int
    public var maxAggregateBytesPayloadLength: Int
    public var maxAttachmentsPerTransfer: Int
    public var maxBatchTotalBytes: Int64
    public var storageSafetyMarginBytes: Int64
    public var sendChunkSize: Int
    public var connectionTimeout: TimeInterval
    public var handshakeTimeout: TimeInterval
    public var peerConsentTimeout: TimeInterval
    public var localConsentTimeout: TimeInterval
    public var keepAliveInterval: TimeInterval
    public var livenessTimeout: TimeInterval
    public var qrSessionTimeout: TimeInterval
    /// Hidden QR visibility requires AES-GCM name decryption and independent device validation.
    /// Keep disabled until the real-device Phase 0 compatibility gate passes for hidden receivers.
    public var allowHiddenQRReceivers: Bool

    public init(
        maxFrameLength: Int = 5 * 1024 * 1024,
        maxBytesPayloadLength: Int = 5 * 1024 * 1024,
        maxAggregateBytesPayloadLength: Int = 16 * 1024 * 1024,
        maxAttachmentsPerTransfer: Int = 1000,
        maxBatchTotalBytes: Int64 = 100 * 1024 * 1024 * 1024,
        storageSafetyMarginBytes: Int64 = 64 * 1024 * 1024,
        sendChunkSize: Int = 512 * 1024,
        connectionTimeout: TimeInterval = 5,
        handshakeTimeout: TimeInterval = 20,
        peerConsentTimeout: TimeInterval = 120,
        localConsentTimeout: TimeInterval = 180,
        keepAliveInterval: TimeInterval = 10,
        livenessTimeout: TimeInterval = 35,
        qrSessionTimeout: TimeInterval = 300,
        allowHiddenQRReceivers: Bool = false
    ) {
        self.maxFrameLength = max(4096, maxFrameLength)
        self.maxBytesPayloadLength = max(4096, maxBytesPayloadLength)
        self.maxAggregateBytesPayloadLength = max(maxBytesPayloadLength, maxAggregateBytesPayloadLength)
        self.maxAttachmentsPerTransfer = max(1, maxAttachmentsPerTransfer)
        self.maxBatchTotalBytes = max(1, maxBatchTotalBytes)
        self.storageSafetyMarginBytes = max(0, storageSafetyMarginBytes)
        self.sendChunkSize = max(4096, min(sendChunkSize, maxFrameLength - 4096))
        self.connectionTimeout = max(1, connectionTimeout)
        self.handshakeTimeout = max(1, handshakeTimeout)
        self.peerConsentTimeout = max(5, peerConsentTimeout)
        self.localConsentTimeout = max(5, localConsentTimeout)
        self.keepAliveInterval = max(1, keepAliveInterval)
        self.livenessTimeout = max(keepAliveInterval + 2, livenessTimeout)
        self.qrSessionTimeout = max(10, qrSessionTimeout)
        self.allowHiddenQRReceivers = allowHiddenQRReceivers
    }

    public static let `default` = QuickShareConfiguration()
}

public enum QuickShareDeviceType: Int, Sendable, Equatable, Hashable, CaseIterable {
    case unknown = 0
    case phone = 1
    case tablet = 2
    case laptop = 3
    case car = 4
    case foldable = 5
    case xr = 6

    public init(rawWireValue: Int) {
        self = QuickShareDeviceType(rawValue: rawWireValue) ?? .unknown
    }

    public var systemImageName: String {
        switch self {
        case .phone: return "iphone"
        case .tablet: return "ipad"
        case .laptop: return "laptopcomputer"
        case .car: return "car.fill"
        case .foldable: return "ipad.landscape"
        case .xr: return "visionpro"
        case .unknown: return "display"
        }
    }

    public var label: String {
        switch self {
        case .phone: return "Phone"
        case .tablet: return "Tablet"
        case .laptop: return "Computer"
        case .car: return "Car"
        case .foldable: return "Foldable"
        case .xr: return "XR Device"
        case .unknown: return "Device"
        }
    }
}

public enum QuickShareVendorID: UInt8, Sendable, Equatable, Hashable {
    case none = 0
    case samsung = 1
}

/// Discovered Quick Share peer on the local Wi-Fi LAN.
public struct QuickSharePeer: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let endpointID: String
    public let displayName: String
    public let deviceType: QuickShareDeviceType
    public let vendorID: QuickShareVendorID?
    public let isHidden: Bool
    public let qrCodeData: Data?
    public let matchedByQRToken: Bool
    public let discoveredAt: Date

    public init(
        id: String,
        endpointID: String,
        displayName: String,
        deviceType: QuickShareDeviceType,
        vendorID: QuickShareVendorID? = nil,
        isHidden: Bool = false,
        qrCodeData: Data? = nil,
        matchedByQRToken: Bool = false,
        discoveredAt: Date = Date()
    ) {
        self.id = id
        self.endpointID = endpointID
        self.displayName = displayName
        self.deviceType = deviceType
        self.vendorID = vendorID
        self.isHidden = isHidden
        self.qrCodeData = qrCodeData
        self.matchedByQRToken = matchedByQRToken
        self.discoveredAt = discoveredAt
    }
}

public enum QuickShareAttachmentType: String, Sendable, Equatable {
    case unknown
    case image
    case video
    case audio
    case document
    case contactCard
    case androidApp
}

public struct QuickShareAttachment: Identifiable, Sendable, Equatable {
    public let id: Int64
    public let fileName: String
    public let size: Int64
    public let mimeType: String
    public let type: QuickShareAttachmentType

    public init(
        id: Int64,
        fileName: String,
        size: Int64,
        mimeType: String,
        type: QuickShareAttachmentType = .unknown
    ) {
        self.id = id
        self.fileName = fileName
        self.size = size
        self.mimeType = mimeType
        self.type = type
    }
}

public struct QuickShareConsentRequest: Identifiable, Sendable, Equatable {
    public var id: UUID { sessionID }
    public let sessionID: UUID
    public let consentToken: UUID
    public let peerName: String
    public let peerDeviceType: QuickShareDeviceType
    public let pinCode: String
    public let attachments: [QuickShareAttachment]
    public let totalBytes: Int64
    public let createdAt: Date

    public init(
        sessionID: UUID,
        consentToken: UUID,
        peerName: String,
        peerDeviceType: QuickShareDeviceType,
        pinCode: String,
        attachments: [QuickShareAttachment],
        totalBytes: Int64,
        createdAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.consentToken = consentToken
        self.peerName = peerName
        self.peerDeviceType = peerDeviceType
        self.pinCode = pinCode
        self.attachments = attachments
        self.totalBytes = totalBytes
        self.createdAt = createdAt
    }
}

public enum QuickShareSessionRole: String, Sendable, Equatable {
    case inbound
    case outbound
}

public enum QuickShareTransferPhase: String, Sendable, Equatable {
    case connecting
    case handshaking
    case awaitingConsent
    case transferring
    case finalizing
    case completed
    case rejected
    case cancelled
    case failed

    public var isTerminal: Bool {
        switch self {
        case .completed, .rejected, .cancelled, .failed:
            return true
        case .connecting, .handshaking, .awaitingConsent, .transferring, .finalizing:
            return false
        }
    }
}

public struct QuickShareTransferSnapshot: Identifiable, Sendable, Equatable {
    public var id: UUID { sessionID }
    public let sessionID: UUID
    public let role: QuickShareSessionRole
    public let peerName: String
    public let peerDeviceType: QuickShareDeviceType
    public let pinCode: String?
    public let attachments: [QuickShareAttachment]
    public let bytesTransferred: Int64
    public let totalBytes: Int64
    public let currentFileIndex: Int
    public let currentFileName: String?
    public let phase: QuickShareTransferPhase
    public let savedURLs: [URL]
    public let errorMessage: String?
    public let startedAt: Date
    public let finishedAt: Date?

    public init(
        sessionID: UUID,
        role: QuickShareSessionRole,
        peerName: String,
        peerDeviceType: QuickShareDeviceType,
        pinCode: String? = nil,
        attachments: [QuickShareAttachment],
        bytesTransferred: Int64,
        totalBytes: Int64,
        currentFileIndex: Int = 0,
        currentFileName: String? = nil,
        phase: QuickShareTransferPhase,
        savedURLs: [URL] = [],
        errorMessage: String? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.role = role
        self.peerName = peerName
        self.peerDeviceType = peerDeviceType
        self.pinCode = pinCode
        self.attachments = attachments
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.currentFileIndex = currentFileIndex
        self.currentFileName = currentFileName
        self.phase = phase
        self.savedURLs = savedURLs
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    public var progressFraction: Double {
        if phase == .completed { return 1.0 }
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
    }
}

public enum QuickShareAdvertiserState: Sendable, Equatable {
    case disabled
    case starting
    case advertising(endpointID: String, port: UInt16)
    case stopping
    case failed(String)
}

public enum QuickShareQRState: Sendable, Equatable {
    case inactive
    case awaitingMatchingReceiver(generation: UUID, url: String)
    case matched(generation: UUID, peerName: String)
    case finished(generation: UUID)
    case failed(generation: UUID, reason: String)
    case cancelled(generation: UUID)
}

public enum QuickShareCancellationReason: String, Sendable, Equatable {
    case userRejected
    case userCanceled
    case remoteCanceled
    case notEnoughSpace
    case unsupportedAttachmentType
    case unsupportedDirectory
    case timedOut
}

public enum QuickShareCoreError: Error, LocalizedError, Sendable, Equatable {
    case invalidEndpointInfo(String)
    case protocolError(String)
    case requiredFieldMissing(String)
    case ukey2Error(String)
    case cryptographicError(String)
    case unsupportedAttachment(String)
    case unsupportedDirectory(String)
    case unsupportedMedium(String)
    case invalidFileName(String)
    case destinationUnavailable(String)
    case insufficientStorage(required: Int64, available: Int64)
    case fileIO(String)
    case fileModifiedDuringTransfer(String)
    case canceled(QuickShareCancellationReason)
    case timedOut(String)
    case network(String)
    case localNetworkPermissionDenied(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpointInfo(let msg):
            return "Invalid Quick Share endpoint metadata: \(msg)"
        case .protocolError(let msg):
            return "Quick Share communication error: \(msg)"
        case .requiredFieldMissing(let field):
            return "Malformed Quick Share message (missing \(field))."
        case .ukey2Error(let msg):
            return "Quick Share key exchange failed: \(msg)"
        case .cryptographicError(let msg):
            return "Quick Share encryption error: \(msg)"
        case .unsupportedAttachment(let msg):
            return msg
        case .unsupportedDirectory(let msg):
            return msg
        case .unsupportedMedium(let msg):
            return msg
        case .invalidFileName(let name):
            return "Unsafe or invalid filename \"\(name)\"."
        case .destinationUnavailable(let msg):
            return "Destination folder unavailable: \(msg)"
        case .insufficientStorage(let required, let available):
            let req = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            let avail = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            return "Not enough disk space. Need \(req), but only \(avail) is available."
        case .fileIO(let msg):
            return "File error: \(msg)"
        case .fileModifiedDuringTransfer(let msg):
            return "Source file changed or disappeared during transfer: \(msg)"
        case .canceled(let reason):
            switch reason {
            case .userRejected: return "Transfer was declined."
            case .userCanceled: return "Transfer canceled."
            case .remoteCanceled: return "Transfer canceled by the other device."
            case .notEnoughSpace: return "The receiving device doesn't have enough storage space."
            case .unsupportedAttachmentType: return "This attachment type isn't supported yet."
            case .unsupportedDirectory: return "Folders aren't supported yet — select regular files."
            case .timedOut: return "Transfer request timed out."
            }
        case .timedOut(let msg):
            return msg
        case .network(let msg):
            return "Network error: \(msg)"
        case .localNetworkPermissionDenied(let msg):
            return msg
        }
    }
}

public enum QuickShareEvent: Sendable, Equatable {
    case advertiserStateChanged(QuickShareAdvertiserState)
    case scannerStateChanged(isBrowsing: Bool, error: String?)
    case discoveredPeersChanged([QuickSharePeer])
    case qrStateChanged(QuickShareQRState)
    case inboundConsentRequired(QuickShareConsentRequest)
    case consentDismissed(sessionID: UUID)
    case sessionUpdated(QuickShareTransferSnapshot)
    case diagnosticLog(String)
}
