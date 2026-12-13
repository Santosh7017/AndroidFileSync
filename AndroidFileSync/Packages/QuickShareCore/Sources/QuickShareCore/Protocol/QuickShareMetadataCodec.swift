import Foundation
import CryptoKit

enum DecodedQuickShareFrame {
    case pairedKeyEncryption(qrCodeHandshakeData: Data?)
    case pairedKeyResult(status: Sharing_Nearby_PairedKeyResultFrame.Status)
    case introduction(attachments: [QuickShareAttachment], totalBytes: Int64)
    case response(status: Sharing_Nearby_ConnectionResponseFrame.Status)
    case progressUpdate
    case cancel
    case other(Sharing_Nearby_V1Frame.FrameType)

    var diagnosticSummary: String {
        switch self {
        case .pairedKeyEncryption(let qr): return "PAIRED_KEY_ENCRYPTION qrSignaturePresent=\(qr != nil)"
        case .pairedKeyResult(let status): return "PAIRED_KEY_RESULT status=\(status)"
        case .introduction(let files, let bytes): return "INTRODUCTION files=\(files.count) bytes=\(bytes)"
        case .response(let status): return "RESPONSE status=\(status)"
        case .progressUpdate: return "PROGRESS_UPDATE"
        case .cancel: return "CANCEL"
        case .other(let type): return "OTHER type=\(type)"
        }
    }
}

enum QuickShareMetadataCodec {
    /// A fresh, unregistered identity key provides a structurally valid DER
    /// signature. It does not authenticate a Google contact or grant consent.
    /// QR auto-accept proof is a separate 64-byte P1363 signature.
    static func makePairedKeyEncryption(
        authenticationToken: Data,
        role: QuickShareSessionRole,
        qrCodeHandshakeData: Data? = nil,
        signingKey: P256.Signing.PrivateKey? = nil
    ) throws -> Data {
        guard authenticationToken.count == 32 else {
            throw QuickShareCoreError.cryptographicError("Paired-key authentication token must contain 32 bytes")
        }
        let key = signingKey ?? P256.Signing.PrivateKey()
        let challenge = Data([role == .outbound ? 0x01 : 0x02]) + authenticationToken
        var paired = Sharing_Nearby_PairedKeyEncryptionFrame()
        paired.secretIDHash = try Data.secureRandomBytes(count: 6)
        paired.signedData = try key.signature(for: challenge).derRepresentation
        if let proof = qrCodeHandshakeData { paired.qrCodeHandshakeData = proof }
        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .pairedKeyEncryption
        frame.v1.pairedKeyEncryption = paired
        return try frame.serializedData()
    }

    /// Legacy unverified peer fixture/compatibility packet. Active sessions use
    /// the authentication-token overload above instead of random signature data.
    static func makePairedKeyEncryption(qrCodeHandshakeData: Data? = nil) throws -> Data {
        var paired = Sharing_Nearby_PairedKeyEncryptionFrame()
        paired.secretIDHash = try Data.secureRandomBytes(count: 6)
        paired.signedData = try Data.secureRandomBytes(count: 72)
        if let qrSignature = qrCodeHandshakeData {
            paired.qrCodeHandshakeData = qrSignature
        }

        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .pairedKeyEncryption
        frame.v1.pairedKeyEncryption = paired
        return try frame.serializedData()
    }

    static func makePairedKeyResult(status: Sharing_Nearby_PairedKeyResultFrame.Status = .unable) throws -> Data {
        var result = Sharing_Nearby_PairedKeyResultFrame()
        result.status = status
        result.osType = .macos

        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .pairedKeyResult
        frame.v1.pairedKeyResult = result
        return try frame.serializedData()
    }

    static func makeIntroduction(attachments: [QuickShareAttachment]) throws -> Data {
        guard !attachments.isEmpty else {
            throw QuickShareCoreError.unsupportedAttachment("No attachments to send")
        }

        var intro = Sharing_Nearby_IntroductionFrame()
        intro.useCase = .nearbyShare
        for item in attachments {
            var meta = Sharing_Nearby_FileMetadata()
            meta.name = item.fileName
            meta.payloadID = item.id
            meta.size = item.size
            meta.mimeType = item.mimeType
            meta.type = wireFileType(from: item.type)
            intro.fileMetadata.append(meta)
        }

        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .introduction
        frame.v1.introduction = intro
        return try frame.serializedData()
    }

    static func makeConnectionResponse(status: Sharing_Nearby_ConnectionResponseFrame.Status) throws -> Data {
        var resp = Sharing_Nearby_ConnectionResponseFrame()
        resp.status = status

        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .response
        frame.v1.connectionResponse = resp
        return try frame.serializedData()
    }

    static func makeCancel() throws -> Data {
        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        frame.v1.type = .cancel
        return try frame.serializedData()
    }

    static func decode(
        _ data: Data,
        configuration: QuickShareConfiguration = .default
    ) throws -> DecodedQuickShareFrame {
        let frame: Sharing_Nearby_Frame
        do {
            frame = try Sharing_Nearby_Frame(serializedData: data)
        } catch {
            throw QuickShareCoreError.protocolError("Invalid Sharing_Nearby_Frame: \(error.localizedDescription)")
        }

        guard frame.hasVersion, frame.version == .v1, frame.hasV1, frame.v1.hasType else {
            throw QuickShareCoreError.requiredFieldMissing("Sharing_Nearby_Frame.version|v1.type")
        }

        switch frame.v1.type {
        case .cancel:
            return .cancel

        case .pairedKeyEncryption:
            guard frame.v1.hasPairedKeyEncryption else {
                throw QuickShareCoreError.requiredFieldMissing("v1.pairedKeyEncryption")
            }
            let enc = frame.v1.pairedKeyEncryption
            let qrData = enc.hasQrCodeHandshakeData ? enc.qrCodeHandshakeData : nil
            return .pairedKeyEncryption(qrCodeHandshakeData: qrData)

        case .pairedKeyResult:
            guard frame.v1.hasPairedKeyResult else {
                throw QuickShareCoreError.requiredFieldMissing("v1.pairedKeyResult")
            }
            return .pairedKeyResult(status: frame.v1.pairedKeyResult.status)

        case .introduction:
            guard frame.v1.hasIntroduction else {
                throw QuickShareCoreError.requiredFieldMissing("v1.introduction")
            }
            let (attachments, totalBytes) = try validateIntroduction(frame.v1.introduction, configuration: configuration)
            return .introduction(attachments: attachments, totalBytes: totalBytes)

        case .response:
            guard frame.v1.hasConnectionResponse else {
                throw QuickShareCoreError.requiredFieldMissing("v1.connectionResponse")
            }
            let resp = frame.v1.connectionResponse
            guard resp.hasStatus else {
                throw QuickShareCoreError.requiredFieldMissing("connectionResponse.status")
            }
            return .response(status: resp.status)

        case .progressUpdate:
            // Legacy Android senders still emit this advisory message. Its
            // optional progress/start_transfer fields never authorize writes,
            // select a transport, or establish actual file completion.
            return .progressUpdate

        default:
            return .other(frame.v1.type)
        }
    }

    static func validateIntroduction(
        _ intro: Sharing_Nearby_IntroductionFrame,
        configuration: QuickShareConfiguration
    ) throws -> ([QuickShareAttachment], Int64) {
        // MVP supports regular files only. Reject text/URL/Wi-Fi/app/stream introductions cleanly.
        guard intro.textMetadata.isEmpty,
              intro.wifiCredentialsMetadata.isEmpty,
              intro.appMetadata.isEmpty,
              intro.streamMetadata.isEmpty else {
            throw QuickShareCoreError.unsupportedAttachment("Only regular files are supported by Quick Share in this version.")
        }

        guard !intro.fileMetadata.isEmpty else {
            throw QuickShareCoreError.unsupportedAttachment("Introduction contains no supported file attachments.")
        }

        guard intro.fileMetadata.count <= configuration.maxAttachmentsPerTransfer else {
            throw QuickShareCoreError.unsupportedAttachment(
                "Transfer contains \(intro.fileMetadata.count) files, exceeding limit \(configuration.maxAttachmentsPerTransfer)."
            )
        }

        var seenPayloadIDs = Set<Int64>()
        seenPayloadIDs.reserveCapacity(intro.fileMetadata.count)
        var result: [QuickShareAttachment] = []
        result.reserveCapacity(intro.fileMetadata.count)
        var totalBytes: Int64 = 0

        for file in intro.fileMetadata {
            guard file.hasPayloadID, file.hasSize, file.hasName else {
                throw QuickShareCoreError.requiredFieldMissing("FileMetadata.name|payload_id|size")
            }
            guard !file.hasParentFolder || file.parentFolder.isEmpty else {
                throw QuickShareCoreError.unsupportedAttachment("Folder structure metadata is not supported yet.")
            }
            guard seenPayloadIDs.insert(file.payloadID).inserted else {
                throw QuickShareCoreError.protocolError("Duplicate payload ID \(file.payloadID) in introduction")
            }
            guard file.size >= 0 else {
                throw QuickShareCoreError.protocolError("Negative file size \(file.size) for \"\(file.name)\"")
            }
            let (nextTotal, overflowed) = totalBytes.addingReportingOverflow(file.size)
            guard !overflowed, nextTotal <= configuration.maxBatchTotalBytes else {
                throw QuickShareCoreError.protocolError("Declared batch total size exceeds supported bounds")
            }
            totalBytes = nextTotal

            try ReceivedFileStore.validateIncomingFileName(file.name)

            result.append(QuickShareAttachment(
                id: file.payloadID,
                fileName: file.name,
                size: file.size,
                mimeType: file.mimeType,
                type: domainFileType(from: file.type)
            ))
        }

        return (result, totalBytes)
    }

    private static func domainFileType(from wire: Sharing_Nearby_FileMetadata.TypeEnum) -> QuickShareAttachmentType {
        switch wire {
        case .image: return .image
        case .video: return .video
        case .audio: return .audio
        case .document: return .document
        case .contactCard: return .contactCard
        case .androidApp: return .androidApp
        case .unknown: return .unknown
        }
    }

    private static func wireFileType(from domain: QuickShareAttachmentType) -> Sharing_Nearby_FileMetadata.TypeEnum {
        switch domain {
        case .image: return .image
        case .video: return .video
        case .audio: return .audio
        case .document: return .document
        case .contactCard: return .contactCard
        case .androidApp: return .androidApp
        case .unknown: return .unknown
        }
    }
}
